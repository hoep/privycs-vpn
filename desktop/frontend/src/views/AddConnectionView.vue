<template>
  <div class="p-4 overflow-y-auto max-h-[calc(100vh-7rem)]">
    <div class="flex items-center justify-between mb-4">
      <div class="flex items-center gap-2">
        <button @click="$router.back()" class="text-gray-500 dark:text-gray-400 hover:text-gray-900 dark:hover:text-white">
          <ArrowLeftIcon class="w-5 h-5" />
        </button>
        <h2 class="text-sm font-semibold text-gray-600 dark:text-gray-300">
          {{ targetConnection ? $t('add-connection.title-add-protocol', { name: targetConnection.name }) : $t('add-connection.title') }}
        </h2>
      </div>
      <div class="flex items-center gap-2">
        <!-- QR code scan entry point. Opens a modal with the webcam and
             a BarcodeDetector-backed scanning loop. Accepts WireGuard
             raw-config QRs and Privycs enrollment URLs identically to
             the Android side. -->
        <button
          @click="showQrScanner = true"
          class="text-xs text-primary-400 hover:text-primary-300 flex items-center gap-1"
          :title="$t('add-connection.button.scan-qr-title')"
        >
          <QrCodeIcon class="w-4 h-4" />
          {{ $t('add-connection.button.scan-qr') }}
        </button>
        <button
          v-if="hasApiKey"
          @click="toggleGatewayPanel"
          class="text-xs text-primary-400 hover:text-primary-300 flex items-center gap-1"
        >
          <CloudArrowDownIcon class="w-4 h-4" />
          {{ $t('add-connection.button.gateway') }}
        </button>
      </div>
    </div>

    <!-- Gateway configs panel -->
    <div v-if="showGateway" class="card p-3 mb-4 border border-primary-500/30">
      <div class="flex items-center justify-between mb-2">
        <span class="text-xs font-semibold text-gray-500 dark:text-gray-400">
          {{ targetConnection ? $t('add-connection.gateway.missing-protocols') : $t('add-connection.gateway.configs') }}
        </span>
        <button @click="loadGatewayConfigs" :disabled="loadingGateway" class="text-[10px] text-primary-400 hover:text-primary-300">
          {{ loadingGateway ? $t('add-connection.gateway.loading') : $t('add-connection.gateway.refresh') }}
        </button>
      </div>
      <p v-if="gatewayError" class="text-[10px] text-red-400 mb-2">{{ gatewayError }}</p>
      <div class="flex items-center justify-end gap-2 mb-2">
        <input
          v-if="gatewayConfigs.length > 1"
          v-model="gatewaySearch"
          type="text"
          :placeholder="$t('add-connection.gateway.search-placeholder')"
          class="flex-1 min-w-0 bg-gray-50 dark:bg-gray-800 px-3 py-1.5 rounded text-xs border border-gray-200 dark:border-gray-700 focus:outline-none focus:ring-1 focus:ring-primary-500"
        />
        <button
          @click="closeGatewayPanel"
          :disabled="!!gatewayImportingId"
          class="text-xs px-2 py-1.5 text-primary-400 hover:text-primary-300 disabled:opacity-50 flex-shrink-0"
        >
          {{ $t('add-connection.gateway.cancel') }}
        </button>
      </div>
      <div v-if="gatewayConfigs.length === 0 && !loadingGateway" class="text-[10px] text-gray-500 text-center py-2">
        {{ $t('add-connection.gateway.no-configs') }}
      </div>
      <div v-else-if="filteredGatewayConfigs.length === 0 && !loadingGateway" class="text-[10px] text-gray-500 text-center py-2">
        {{ $t('add-connection.gateway.no-matches') }}
      </div>
      <div v-else class="space-y-1.5 max-h-64 overflow-y-auto">
        <div
          v-for="rc in filteredGatewayConfigs"
          :key="rc.protocol + '-' + rc.id"
          class="flex items-center justify-between py-1.5 px-2 rounded hover:bg-gray-100 dark:hover:bg-gray-700/50"
        >
          <div class="flex items-center gap-2 min-w-0">
            <!-- Server emits AWG enrollments as protocol="wireguard"
                 + obfuscation_enabled=true. Map to amneziawg here so
                 the icon matches what the user will actually get
                 after download. -->
            <ProtocolIcon
              :protocol="(rc.protocol === 'wireguard' && rc.obfuscation_enabled) ? 'amneziawg' : rc.protocol"
              class="w-4 h-4 flex-shrink-0"
            />
            <div class="min-w-0">
              <span class="text-xs text-gray-700 dark:text-gray-300 truncate block">{{ rc.peer_name }}</span>
              <span class="text-[9px] text-gray-400">{{ rc.interface_name }} / {{ rc.vpn_ip }}</span>
            </div>
          </div>
          <button
            @click.stop="importFromGateway(rc)"
            :disabled="gatewayImportingId === rc.protocol + '-' + rc.id"
            class="text-[10px] px-2 py-1 rounded bg-primary-600 text-white hover:bg-primary-700 disabled:opacity-50 flex-shrink-0"
          >
            {{ gatewayImportingId === rc.protocol + '-' + rc.id ? '...' : $t('add-connection.gateway.import') }}
          </button>
        </div>
      </div>
    </div>

    <!-- File Import -->
    <div class="space-y-4">
      <div class="text-center mb-2">
        <p class="text-xs text-gray-500 dark:text-gray-400">
          {{ targetConnection ? $t('add-connection.intro.add-another') : $t('add-connection.intro.import') }}
        </p>
      </div>

      <!-- Hidden file input -->
      <input ref="fileInput" type="file" class="hidden"
        accept=".conf,.ovpn,.sswan,.p12"
        @change="handleFileSelect" />

      <!-- Drop zone -->
      <div
        class="border-2 border-dashed border-gray-300 dark:border-gray-600 rounded-xl p-8 text-center cursor-pointer hover:border-primary-500/50 hover:bg-primary-500/5 transition-all"
        @click="($refs.fileInput as HTMLInputElement)?.click()"
        @dragover.prevent="dragOver = true"
        @dragleave="dragOver = false"
        @drop.prevent="handleDrop"
        :class="{ 'border-primary-500 bg-primary-500/10': dragOver }"
      >
        <DocumentArrowUpIcon class="w-10 h-10 mx-auto text-gray-500 mb-3" />
        <p class="text-sm text-gray-600 dark:text-gray-300 font-medium">
          {{ dragOver ? $t('add-connection.dropzone.drop-here') : $t('add-connection.dropzone.click-to-select') }}
        </p>
        <p class="text-xs text-gray-500 mt-1">
          {{ $t('add-connection.dropzone.formats-hint') }}
        </p>
      </div>

      <!-- Selected file preview + options -->
      <div v-if="selectedFile" class="space-y-3">
        <div class="card p-4">
          <div class="flex items-center gap-3 mb-3">
            <DocumentTextIcon class="w-8 h-8 text-primary-400 flex-shrink-0" />
            <div class="min-w-0">
              <p class="text-sm text-gray-900 dark:text-white font-medium truncate">{{ selectedFile.name }}</p>
              <p class="text-xs text-gray-500 dark:text-gray-400">
                <span class="font-medium" :class="protocolColor(detectedProtocol)">
                  {{ detectedProtocol ? protocolDisplayName(detectedProtocol) : $t('add-connection.protocol.unknown') }}
                </span>
                / {{ formatFileSize(selectedFile.size) }}
              </p>
            </div>
          </div>

          <!-- Connection name (only for new connections) -->
          <div v-if="!targetConnection">
            <label class="block text-xs text-gray-500 dark:text-gray-400 mb-1">{{ $t('add-connection.form.connection-name') }}</label>
            <input
              v-model="connectionName"
              type="text"
              :placeholder="$t('add-connection.form.connection-name-placeholder')"
              maxlength="64"
              class="input"
            />
            <p v-if="connectionName.length > 50" class="text-[10px] text-gray-400 mt-0.5">
              {{ connectionName.length }}/64
            </p>
          </div>

          <!-- Add to existing connection (only for new connections) -->
          <div v-if="!targetConnection && existingConnections.length > 0" class="mt-3">
            <label class="block text-xs text-gray-500 dark:text-gray-400 mb-1">{{ $t('add-connection.form.add-to-existing') }}</label>
            <AppSelect
              v-model="addToExisting"
              :options="existingConnectionOptions"
            />
          </div>
        </div>

        <button
          @click="importConfig"
          :disabled="importing"
          class="btn-primary w-full py-2.5 text-sm disabled:opacity-50"
        >
          {{ importing ? $t('add-connection.button.importing') : (addToExisting || targetConnection ? $t('add-connection.button.add-protocol-config') : $t('add-connection.button.import-config')) }}
        </button>
      </div>

      <p v-if="error" class="text-xs text-red-400 text-center">{{ error }}</p>
      <p v-if="success" class="text-xs text-green-400 text-center">{{ success }}</p>
    </div>

    <!-- Supported Formats Info -->
    <div class="mt-6 card p-4">
      <h3 class="text-xs font-semibold text-gray-500 dark:text-gray-400 mb-2">{{ $t('add-connection.formats.title') }}</h3>
      <div class="space-y-1.5">
        <div class="flex items-center gap-2">
          <span class="w-1.5 h-1.5 rounded-full bg-red-500"></span>
          <span class="text-xs text-gray-600 dark:text-gray-300">{{ $t('add-connection.formats.wireguard') }}</span>
        </div>
        <div class="flex items-center gap-2">
          <span class="w-1.5 h-1.5 rounded-full bg-orange-400"></span>
          <span class="text-xs text-gray-600 dark:text-gray-300">{{ $t('add-connection.formats.openvpn') }}</span>
        </div>
        <div class="flex items-center gap-2">
          <span class="w-1.5 h-1.5 rounded-full bg-blue-400"></span>
          <span class="text-xs text-gray-600 dark:text-gray-300">{{ $t('add-connection.formats.ipsec') }}</span>
        </div>
      </div>
    </div>

    <QrScanModal
      v-if="showQrScanner"
      @scanned="handleQrScanned"
      @close="showQrScanner = false"
    />
  </div>
</template>

<script setup lang="ts">
import { ref, computed, onMounted, onUnmounted } from 'vue'
import { useRoute, useRouter } from 'vue-router'
import { useI18n } from 'vue-i18n'
import { ImportConfig, ListConnections, FetchMyProfile, DownloadAndImportConfig, GetSettings, UpdateSettings } from '../../wailsjs/go/main/App'
import AppSelect from '@/components/AppSelect.vue'
import ProtocolIcon from '@/components/ProtocolIcon.vue'
import QrScanModal from '@/components/QrScanModal.vue'
import { parseQrPayload } from '@/util/qrPayload'
import {
  ArrowLeftIcon,
  CloudArrowDownIcon,
  DocumentArrowUpIcon,
  DocumentTextIcon,
  QrCodeIcon,
} from '@heroicons/vue/24/outline'

const route = useRoute()
const router = useRouter()
const { t } = useI18n()

const fileInput = ref<HTMLInputElement | null>(null)
const selectedFile = ref<File | null>(null)
const fileContent = ref('')
const detectedProtocol = ref('')
const connectionName = ref('')
const addToExisting = ref('')
const dragOver = ref(false)
const importing = ref(false)
const error = ref('')
const success = ref('')
const existingConnections = ref<any[]>([])

// Gateway panel state
const hasApiKey = ref(!!localStorage.getItem('privycs-api-user'))
const showGateway = ref(false)
const gatewayConfigs = ref<any[]>([])
const gatewaySearch = ref('')
const loadingGateway = ref(false)
const gatewayError = ref('')
const gatewayImportingId = ref('')

// If connectionId is in query params, we're adding a protocol to existing connection
const targetConnection = computed(() => {
  const id = route.query.connectionId as string
  if (!id) return null
  return existingConnections.value.find(c => c.id === id) || null
})

const existingConnectionOptions = computed(() => {
  return [
    { value: '', label: t('add-connection.option.create-new') },
    ...existingConnections.value.map(conn => ({
      value: conn.id,
      label: `${conn.name} (${conn.protocols?.map((p: any) => protocolShort(p.protocol)).join(', ')})`
    }))
  ]
})

async function loadConnections() {
  try {
    existingConnections.value = await ListConnections() || []
  } catch {
    existingConnections.value = []
  }
}

// Gateway-configs fetched from the gateway API. Multi-config-
// per-protocol (v0.9.15.4): a connection may hold any number of
// configs of any protocol type, including multiples of the same
// protocol. So we don't filter by protocol — every available
// gateway config is offered, even if the connection already
// has one of the same protocol. The user picks which to attach.
//
// The only filter is the user's own search. A Pro account can carry
// well over a hundred configs, so match on BOTH the peer name and the
// interface name: peers are often near-identical ("laptop", "laptop-2")
// and the interface name is what actually disambiguates them.
const filteredGatewayConfigs = computed(() => {
  const q = gatewaySearch.value.trim().toLowerCase()
  if (!q) return gatewayConfigs.value
  return gatewayConfigs.value.filter((rc: any) =>
    (rc.peer_name || '').toLowerCase().includes(q) ||
    (rc.interface_name || '').toLowerCase().includes(q)
  )
})

function toggleGatewayPanel() {
  showGateway.value = !showGateway.value
  if (showGateway.value && gatewayConfigs.value.length === 0) {
    loadGatewayConfigs()
  }
}

function closeGatewayPanel() {
  if (gatewayImportingId.value) return
  showGateway.value = false
  gatewaySearch.value = ''
  gatewayError.value = ''
}

// Escape closes the gateway panel first, then leaves the page.
function onEscape(e: KeyboardEvent) {
  if (e.key !== 'Escape' || e.defaultPrevented || showQrScanner.value || document.querySelector('.fixed.inset-0')) return
  if (showGateway.value) closeGatewayPanel()
  else if (!importing.value) router.back()
}
onMounted(() => window.addEventListener('keydown', onEscape))
onUnmounted(() => window.removeEventListener('keydown', onEscape))

async function loadGatewayConfigs() {
  loadingGateway.value = true
  gatewayError.value = ''
  try {
    const profile = await FetchMyProfile()
    gatewayConfigs.value = profile.configs || []
    localStorage.setItem('privycs-api-user', profile.user)
    hasApiKey.value = true
  } catch (e: any) {
    gatewayError.value = e?.toString()?.replace('Error: ', '') || t('add-connection.error.failed-to-connect')
    gatewayConfigs.value = []
  } finally {
    loadingGateway.value = false
  }
}

async function importFromGateway(rc: any) {
  const key = rc.protocol + '-' + rc.id
  gatewayImportingId.value = key
  error.value = ''
  gatewayError.value = ''
  try {
    const connID = targetConnection.value?.id || ''
    await DownloadAndImportConfig(rc.protocol, rc.id, rc.peer_name, connID)
    success.value = connID
      ? t('add-connection.success.protocol-added-from-gateway', { protocol: protocolDisplayName(rc.protocol) })
      : t('add-connection.success.imported-from-gateway')
    await new Promise(resolve => setTimeout(resolve, 500))
    router.push('/connection')
  } catch (e: any) {
    const msg = e?.toString()?.replace('Error: ', '') || t('add-connection.error.unknown')
    // Show errors inline inside the gateway panel (where the user just
    // clicked) instead of in the file-import error slot far below — the
    // file-import error renders below the gateway list and was easy to
    // miss when the gateway list is long enough to scroll past it.
    gatewayError.value = t('add-connection.error.gateway-import-failed', { msg })
  } finally {
    gatewayImportingId.value = ''
  }
}

function handleFileSelect(e: Event) {
  const input = e.target as HTMLInputElement
  if (!input.files?.length) return
  processFile(input.files[0])
}

function handleDrop(e: DragEvent) {
  dragOver.value = false
  if (!e.dataTransfer?.files?.length) return
  processFile(e.dataTransfer.files[0])
}

// QR scanner state and handler. Opens the webcam-backed modal and
// routes the decoded payload through the shared parser so WG configs
// land in the same fileContent pipeline as a drag-drop import, and
// Privycs enrollment URLs auto-fill the gateway URL / API key before
// opening the gateway panel.
const showQrScanner = ref(false)

async function handleQrScanned(raw: string) {
  showQrScanner.value = false
  const payload = parseQrPayload(raw)
  if (payload.kind === 'wireguard') {
    // Feed the WireGuard config through the same pipeline as a file
    // import so downstream name-deriving and protocol-detect logic
    // stays in one place.
    fileContent.value = payload.content
    detectedProtocol.value = 'wireguard'
    if (!connectionName.value) connectionName.value = t('add-connection.default-scanned-name')
    selectedFile.value = null
    error.value = ''
    success.value = ''
  } else if (payload.kind === 'privycs') {
    // Store gateway credentials if supplied and pop open the gateway
    // panel so the user can pick which protocol to import. Does NOT
    // auto-import because we don't know which protocol(s) the user
    // wants and the list may be filtered by "add to existing" mode.
    if (payload.gatewayUrl && payload.apiKey) {
      try {
        const currentSettings = await GetSettings()
        currentSettings.gateway_url = payload.gatewayUrl
        currentSettings.api_key = payload.apiKey
        await UpdateSettings(currentSettings)
      } catch (e) {
        error.value = t('add-connection.error.store-credentials', { error: String(e) })
        return
      }
    }
    showGateway.value = true
    await loadGatewayConfigs()
  } else {
    error.value = t('add-connection.error.qr-not-recognised')
  }
}

function processFile(file: File) {
  selectedFile.value = file
  error.value = ''
  success.value = ''

  const name = file.name.toLowerCase()
  // .conf is shared between WG and AWG — same grammar, AWG just
  // has extra [Interface] keys. Initial guess from extension is
  // WIREGUARD; the FileReader callback below upgrades to AMNEZIAWG
  // when it sees the AWG-specific keys. .ovpn / .sswan are
  // unambiguous.
  if (name.endsWith('.conf')) detectedProtocol.value = 'wireguard'
  else if (name.endsWith('.ovpn')) detectedProtocol.value = 'openvpn'
  else if (name.endsWith('.sswan')) detectedProtocol.value = 'ipsec'
  else detectedProtocol.value = ''

  connectionName.value = file.name.replace(/\.(conf|ovpn|sswan|p12)$/i, '')

  const reader = new FileReader()
  reader.onload = () => {
    fileContent.value = reader.result as string
    if (!detectedProtocol.value) {
      if (fileContent.value.includes('[Interface]')) detectedProtocol.value = 'wireguard'
      else if (fileContent.value.includes('remote ') || fileContent.value.includes('<ca>')) detectedProtocol.value = 'openvpn'
    }
    // AWG content-detection: any of Jc/Jmin/Jmax/S1-4/H1-4/I1-5
    // in the [Interface] section promotes a WireGuard guess to
    // AmneziaWG. Matches ConfigParser.detectProtocol() on Android
    // and the desktop Go side's DetectVariant().
    if (detectedProtocol.value === 'wireguard' &&
        /(?:^|\n)[ \t]*(?:Jc|Jmin|Jmax|S[1-4]|H[1-4]|I[1-5])[ \t]*=/i.test(fileContent.value)) {
      detectedProtocol.value = 'amneziawg'
    }
  }
  reader.readAsText(file)
}

async function importConfig() {
  if (!fileContent.value || !detectedProtocol.value) {
    error.value = t('add-connection.error.cannot-detect-protocol')
    return
  }

  importing.value = true
  error.value = ''

  try {
    // Determine target: existing connection (from query or dropdown) or new
    const connID = targetConnection.value?.id || addToExisting.value || ''
    const name = connID ? '' : connectionName.value // don't rename existing connections

    await ImportConfig(
      detectedProtocol.value,
      fileContent.value,
      selectedFile.value?.name || '',
      name,
      connID
    )
    success.value = connID
      ? t('add-connection.success.protocol-added', { protocol: protocolDisplayName(detectedProtocol.value) })
      : t('add-connection.success.imported')
    // Wait for success message to be visible, then navigate
    await new Promise(resolve => setTimeout(resolve, 500))
    router.push('/connection')
  } catch (e: any) {
    const msg = e?.toString() || ''
    if (msg.includes('invalid config')) error.value = t('add-connection.error.invalid-config')
    else if (msg.includes('unsupported')) error.value = t('add-connection.error.unsupported')
    else error.value = t('add-connection.error.import-failed')
  } finally {
    importing.value = false
  }
}

function protocolDisplayName(proto: string): string {
  switch (proto) {
    case 'amneziawg': return 'AmneziaWG'
    case 'wireguard': return 'WireGuard'
    case 'openvpn': return 'OpenVPN'
    case 'ipsec': return 'IPSec/IKEv2'
    default: return proto
  }
}

function protocolShort(proto: string): string {
  switch (proto) {
    case 'amneziawg': return 'AWG'
    case 'wireguard': return 'WG'
    case 'openvpn': return 'OVPN'
    case 'ipsec': return 'IPSec'
    default: return proto
  }
}

function protocolColor(proto: string): string {
  switch (proto) {
    case 'amneziawg': return 'text-indigo-400'
    case 'wireguard': return 'text-red-400'
    case 'openvpn': return 'text-orange-400'
    case 'ipsec': return 'text-blue-400'
    default: return 'text-gray-400'
  }
}

function formatFileSize(bytes: number): string {
  if (bytes < 1024) return bytes + ' B'
  if (bytes < 1048576) return (bytes / 1024).toFixed(1) + ' KB'
  return (bytes / 1048576).toFixed(1) + ' MB'
}

onMounted(loadConnections)
</script>
