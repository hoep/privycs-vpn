import { defineStore } from 'pinia'
import { ref } from 'vue'
import { Status, Connect, Disconnect, SetProtocol, GetAvailableProtocols, GetVersion } from '../../wailsjs/go/main/App'
import { EventsOn } from '../../wailsjs/runtime/runtime'
import { i18n } from '../i18n'

// Stable error keys the Go backend emits instead of a prose message, so
// the UI can translate them (CLAUDE.md: the backend emits keys, the
// frontend translates). Matched BEFORE the keyword heuristics below —
// those are last-resort pattern matching and would otherwise swallow a
// precise message into a generic one.
const BACKEND_ERROR_KEYS = ['ppk_requires_macos', 'ppk_unsupported_windows', 'ppk_helper_outdated', 'ppk_profile_invalid', 'credentials_missing', 'credentials_rejected', 'openvpn_fault_cipher', 'openvpn_fault_certificate', 'openvpn_fault_untrusted', 'openvpn_helper_missing', 'openvpn_helper_outdated'] as const

// Map raw backend errors to user-friendly messages.
// Backend errors often contain Go stack details that confuse end users.
// Matches the Android error-mapping fidelity (PrivycsLogger + VpnStatus.error
// in VpnServiceManager) so cross-device users see consistent wording.
function friendlyError(e: any, fallback: string): string {
  const msg = (e?.toString() || '').toLowerCase()

  // Stable backend keys first — see BACKEND_ERROR_KEYS.
  for (const key of BACKEND_ERROR_KEYS) {
    if (msg.includes(key)) return i18n.global.t(`errors.${key}`)
  }

  // "certificate_expired:YYYY-MM-DD" — the client certificate has ended.
  const ended = msg.match(/certificate_expired:(\d{4})-(\d{2})-(\d{2})/)
  if (ended) {
    const date = new Date(+ended[1], +ended[2] - 1, +ended[3])
    return i18n.global.t('errors.certificate_expired', { date: date.toLocaleDateString(i18n.global.locale.value) })
  }

  // Auth / certificate failures — most common real-world failure mode.
  // OpenVPN emits "AUTH_FAILED" or "TLS Error", WireGuard "unknown peer",
  // strongSwan "authentication failed".
  if (msg.includes('auth_failed') || msg.includes('auth failed') || msg.includes('authentication')) {
    return 'Authentication failed — your credentials or certificate may be invalid'
  }
  if (msg.includes('tls error') || msg.includes('tls handshake') || msg.includes('certificate')) {
    return 'TLS / certificate error — server identity could not be verified'
  }
  if (msg.includes('unknown peer') || msg.includes('key mismatch')) {
    return 'WireGuard key mismatch — re-import your config from the gateway'
  }

  // DNS / connectivity. Seen with proto udp6 when the client's resolver
  // strips AAAA records, or when the gateway hostname is wrong.
  if (msg.includes('resolve') || msg.includes('no such host') || msg.includes('name resolution')) {
    return 'Could not resolve the server hostname — check your DNS and internet connection'
  }
  if (msg.includes('connection refused') || msg.includes('econnrefused')) {
    return 'Server refused the connection — the VPN service may be down or the port is blocked'
  }
  if (msg.includes('no route to host') || msg.includes('network unreachable')) {
    return 'Server is unreachable — check your network or firewall'
  }

  // Tunnel-setup failures.
  if (msg.includes('did not come up') || msg.includes('timed out') || msg.includes('timeout')) {
    return 'Tunnel did not come up in time — check the Logs view for details'
  }
  if (msg.includes('tun')) {
    if (msg.includes('open') || msg.includes('create')) {
      return 'Could not open the TUN device — another VPN may already be active'
    }
  }

  // Permission / privilege failures.
  if (msg.includes('permission') || msg.includes('denied') || msg.includes('not permitted')) {
    return 'Permission denied — admin/root privileges are required for VPN setup'
  }
  if (msg.includes('helper') && (msg.includes('install') || msg.includes('reachable'))) {
    return 'Privileged helper is not installed — see Settings to install it'
  }

  // Config / import.
  if (msg.includes('parse') || msg.includes('invalid config') || msg.includes('malformed')) {
    return 'Configuration file could not be parsed — it may be corrupt or incomplete'
  }

  // Environmental.
  if (msg.includes('not found')) return 'VPN software is not installed on this system'
  if (msg.includes('no active protocol')) return 'No protocol configured — import a config first'
  if (msg.includes('not available')) return 'This protocol is not available on your system'
  if (msg.includes('already')) return 'A tunnel is already running — disconnect first'

  // Catch-all — use fallback instead of leaking raw Go error.
  return fallback
}

// SPEED_HISTORY_LEN is the number of bytes/sec samples retained for the
// sparkline chart. 30 samples at 2s poll interval = 60s of history,
// enough to show a meaningful trend without being visually noisy.
const SPEED_HISTORY_LEN = 30

// Ignore speed samples that arrive sooner than this after the previous one. The
// backend emits status once a second; anything faster is an out-of-band UI read
// whose byte delta is ~0 and would only inject a false 0 B/s.
const MIN_SAMPLE_INTERVAL_MS = 250

// Consecutive below-baseline samples after which a counter regression is taken as
// a genuine reset (tunnel restart / protocol switch) rather than a transient
// backend hiccup, and the lower value is accepted as the new baseline.
const REGRESSION_TOLERANCE = 3

export const useVpnStore = defineStore('vpn', () => {
  const status = ref<any>(null)
  const protocols = ref<any[]>([])
  const version = ref('')
  const loading = ref(false)
  const error = ref('')
  // v1.0.5: IPv6 leak warning surfaced from the Go backend via the
  // 'vpn:ipv6_leak_warning' event. Backend emits a stable key + an
  // optional detail string; the ConnectionView renders the i18n'd
  // warnings.<key> message in a red banner. Cleared on disconnect.
  const ipv6Warning = ref<{ key: string; detail: string } | null>(null)

  // Rolling speed history in bytes/second, computed from successive
  // bytes_rx / bytes_tx deltas. Each array is a fixed-length ring
  // buffer of the most-recent SPEED_HISTORY_LEN samples. Oldest first,
  // newest last — echarts renders them in index order.
  const rxSpeedHistory = ref<number[]>(Array(SPEED_HISTORY_LEN).fill(0))
  const txSpeedHistory = ref<number[]>(Array(SPEED_HISTORY_LEN).fill(0))

  let lastBytesRx = 0
  let lastBytesTx = 0
  let lastSampleAt = 0
  // Consecutive samples whose counters sat below the baseline. See the guard in
  // updateSpeedSamples: a transient dip is ignored, a persistent one is a real reset.
  let regressionStreak = 0

  // updateSpeedSamples pushes one new pair into the ring buffers.
  // Deltas are divided by the elapsed wall-clock time (not the nominal
  // poll interval) to cope with missed polls, backgrounded apps, etc.
  // A negative delta (counter wrap or disconnect reset) is clamped to
  // zero so the chart does not dip into negatives.
  function updateSpeedSamples(newStatus: any) {
    if (!newStatus) return
    const connected = !!newStatus.connected
    const now = Date.now()
    const rxBytes = Number(newStatus.bytes_rx || 0)
    const txBytes = Number(newStatus.bytes_tx || 0)

    if (!connected) {
      // Reset on disconnect so the sparkline goes flat immediately
      // instead of holding a stale spike when the user reconnects.
      rxSpeedHistory.value = Array(SPEED_HISTORY_LEN).fill(0)
      txSpeedHistory.value = Array(SPEED_HISTORY_LEN).fill(0)
      lastBytesRx = 0
      lastBytesTx = 0
      lastSampleAt = 0
      regressionStreak = 0
      return
    }

    if (lastSampleAt === 0) {
      // First sample of this connected session: establish baseline.
      lastBytesRx = rxBytes
      lastBytesTx = txBytes
      lastSampleAt = now
      return
    }

    // Defensive guard against the "0 B/s glitch" the user reported.
    // The backend's protocol Status() readers can briefly report
    // bytes_rx=0 / bytes_tx=0 when:
    //   - swanctl --list-sas runs during a CHILD-SA rekey (no in/out
    //     lines in the output, parseSwanctlBytes sums to 0)
    //   - OpenVPN's ByteCountListener desync window after reconnect
    //   - WireGuard tunnel briefly down between handshakes
    // The previous code clamped the resulting negative delta to 0
    // via Math.max(0,…) BUT still wrote rxBytes (= 0) into
    // lastBytesRx, corrupting the baseline. Next real sample then
    // computed (real_now - 0) → spike → ring buffer cycled
    // 0 / spike / 0 / spike, which the user perceives as "Traffic
    // 0 B/s" alternating since the ring-buffer mean is what the
    // sparkline area maps to.
    //
    // Treat any non-monotonic counter regression as "transient
    // backend hiccup, ignore this sample" — keep lastBytesRx +
    // lastSampleAt unchanged so the NEXT real reading produces a
    // delta against the last good baseline. Push 0 to the ring
    // buffer for that interval (no traffic-data-known is the same
    // visual as no-traffic-flowing — a flat second on the chart),
    // but DON'T mutate the baseline.
    // A transient dip lasts one tick and the counter then returns to its true
    // (higher) value — re-baselining to the dip would bill the recovery to one
    // interval and show a spike, so we keep the last good baseline and ignore it.
    // A GENUINE reset (tunnel restarted, protocol switched, counters legitimately
    // restart near zero) looks identical for one tick but PERSISTS — and ignoring
    // that forever would peg the readout at 0 until the next disconnect. Tell them
    // apart by whether it sticks: accept the lower baseline once it has held for
    // REGRESSION_TOLERANCE consecutive samples.
    if (rxBytes < lastBytesRx || txBytes < lastBytesTx) {
      regressionStreak++
      if (regressionStreak >= REGRESSION_TOLERANCE) {
        lastBytesRx = rxBytes
        lastBytesTx = txBytes
        lastSampleAt = now
        regressionStreak = 0
      }
      rxSpeedHistory.value = [...rxSpeedHistory.value.slice(1), 0]
      txSpeedHistory.value = [...txSpeedHistory.value.slice(1), 0]
      return
    }
    regressionStreak = 0

    // The status emitter ticks once a second, but updateSpeedSamples ALSO runs
    // on every ad-hoc fetchStatus() — and the UI fires those from a dozen places
    // (view mounts, connect/disconnect, protocol switch, refresh buttons). Such
    // a call landing right after an emitter tick re-reads counters that haven't
    // moved: delta 0 over a few ms, so a 0 B/s sample lands at the head of the
    // ring and the readout blinks to zero between honest values. Sample only on
    // the emitter's cadence; an out-of-band status read still updates `status`,
    // it just doesn't get a vote on the speed.
    if (now - lastSampleAt < MIN_SAMPLE_INTERVAL_MS) return

    const elapsedSec = Math.max(0.001, (now - lastSampleAt) / 1000)
    const rxSpeed = Math.max(0, (rxBytes - lastBytesRx) / elapsedSec)
    const txSpeed = Math.max(0, (txBytes - lastBytesTx) / elapsedSec)

    rxSpeedHistory.value = [...rxSpeedHistory.value.slice(1), rxSpeed]
    txSpeedHistory.value = [...txSpeedHistory.value.slice(1), txSpeed]

    lastBytesRx = rxBytes
    lastBytesTx = txBytes
    lastSampleAt = now
  }

  async function fetchStatus() {
    try {
      const newStatus = await Status()
      status.value = newStatus
      updateSpeedSamples(newStatus)
      error.value = ''
    } catch (e: any) {
      error.value = friendlyError(e, 'Failed to get status')
    }
  }

  async function fetchProtocols() {
    try {
      protocols.value = await GetAvailableProtocols()
    } catch (e: any) {
      console.error('Failed to get protocols:', e)
    }
  }

  async function connect(protocol?: string) {
    loading.value = true
    error.value = ''
    try {
      await Connect(protocol || '')
      // Fetch full status after connect to ensure all fields
      // (connection_name, protocols, etc.) are populated
      await fetchStatus()
    } catch (e: any) {
      error.value = friendlyError(e, 'Connection failed')
    } finally {
      loading.value = false
    }
  }

  // For connects that do not run through connect(), such as pools.
  function showConnectError(e: any) {
    error.value = friendlyError(e, i18n.global.t('connect.error.pool-connect-failed'))
  }

  // Refresh without dropping the error of the connect just made.
  async function fetchStatusQuietly() {
    const shown = error.value
    await fetchStatus()
    if (shown) error.value = shown
  }

  async function disconnect() {
    loading.value = true
    error.value = ''
    try {
      await Disconnect()
      await fetchStatus()
    } catch (e: any) {
      error.value = friendlyError(e, 'Disconnect failed')
    } finally {
      loading.value = false
    }
  }

  async function switchProtocol(protocol: string) {
    loading.value = true
    error.value = ''
    try {
      await SetProtocol(protocol)
      await fetchStatus()
    } catch (e: any) {
      error.value = friendlyError(e, 'Protocol switch failed')
    } finally {
      loading.value = false
    }
  }

  // Listen for real-time status updates from Go backend
  let unsubscribe: (() => void) | null = null

  function startListening() {
    // Clean up existing listener to prevent memory leaks
    // (e.g. if init() is called multiple times)
    if (unsubscribe) {
      unsubscribe()
    }
    unsubscribe = EventsOn('vpn:status', (data: any) => {
      status.value = data
      updateSpeedSamples(data)
      // Clear stale IPv6 warning whenever we re-evaluate status. Fresh
      // warnings re-fire from the helper on each connect attempt.
      if (!data?.connected) {
        ipv6Warning.value = null
      }
    })
    // v1.0.5: surface IPv6-killswitch failures as a red banner. Was
    // emitted by the Go backend since v0.9.14.96 but no frontend
    // subscriber existed — the warning silently vanished.
    EventsOn('vpn:ipv6_leak_warning', (data: any) => {
      if (data && typeof data === 'object' && data.key) {
        ipv6Warning.value = { key: String(data.key), detail: String(data.detail ?? '') }
      } else if (typeof data === 'string') {
        // Backward compat: pre-v1.0.5 backend emitted a raw English
        // string. Wrap it as an opaque key so the renderer falls
        // through to the raw text via i18n fallback.
        ipv6Warning.value = { key: 'ipv6_leak_legacy', detail: data }
      }
    })
  }

  function stopListening() {
    if (unsubscribe) {
      unsubscribe()
      unsubscribe = null
    }
  }

  // Initialize
  async function init() {
    await fetchStatus()
    await fetchProtocols()
    version.value = await GetVersion()
    startListening()
  }

  return {
    status,
    protocols,
    version,
    loading,
    error,
    ipv6Warning,
    rxSpeedHistory,
    txSpeedHistory,
    fetchStatus,
    fetchProtocols,
    connect,
    showConnectError,
    fetchStatusQuietly,
    disconnect,
    switchProtocol,
    init,
    startListening,
    stopListening,
  }
})

// formatSpeed renders bytes/second as a short, readable string: "B/s",
// "KB/s", "MB/s". Mirrors the ByteCount formatter used elsewhere in
// the app. Exported so SpeedSparkline and ConnectionView can share.
export function formatSpeed(bps: number): string {
  if (!bps || bps < 1) return '0 B/s'
  if (bps < 1024) return `${Math.round(bps)} B/s`
  if (bps < 1024 * 1024) return `${(bps / 1024).toFixed(1)} KB/s`
  if (bps < 1024 * 1024 * 1024) return `${(bps / 1024 / 1024).toFixed(1)} MB/s`
  return `${(bps / 1024 / 1024 / 1024).toFixed(1)} GB/s`
}
