<!--
  MtuOverrideFields — the per-protocol MTU override editor, shared by
  the Settings view (global), the connection modal (per connection) and
  the pool detail view (per pool). All three scopes edit the same shape
  (a protocol -> MTU map) and feed the same resolution chain in the Go
  backend: pool > connection > global.

  Three details that are deliberate rather than incidental:

  * An empty input means "inherit", not 1420. The backend leaves the
    config untouched for an absent value, so the gateway's own MTU (or
    the OS default) still wins. That is why the placeholder says
    inherit and why clearing the box is a first-class action.

  * IPSec cannot honour an MTU on every platform — macOS routes it
    through NEVPNManager, which exposes no MTU at all, and the Linux
    swanctl path is policy-based with no tunnel interface. The backend
    reports that per protocol via GetMtuOverrideSupport. The row then
    carries the reason itself and drops the input entirely: something
    that cannot accept a value should not look like it is waiting for
    one.

  * The four protocols read as ONE control — a single bordered panel
    with hairline separators — rather than four loose full-width text
    fields stacked in a column. Same redesign as the Apple editor in
    v1.1.5.124, and for the same reason: the old layout had no edges
    and no hierarchy, so it read as a debug form rather than a
    setting. The out-of-range marker moved onto the offending field,
    because with four of them a message at the bottom leaves the user
    to work out which number it meant.
-->
<template>
  <div>
    <!-- The protocol panel. -->
    <div
      class="rounded-xl overflow-hidden border border-gray-200 dark:border-white/[0.08]
             bg-gray-50 dark:bg-gray-800/60"
    >
      <div
        v-for="(p, i) in protocols"
        :key="p.key"
        class="flex items-center gap-3 px-3 py-2.5"
        :class="i > 0 ? 'border-t border-gray-200 dark:border-white/[0.08]' : ''"
      >
        <ProtocolIcon
          :protocol="p.key"
          size="sm"
          class="flex-shrink-0"
          :class="isSupported(p.key) ? '' : 'opacity-40 grayscale'"
        />
        <div class="min-w-0 flex-1">
          <p
            class="text-sm font-medium leading-tight"
            :class="isSupported(p.key)
              ? 'text-gray-900 dark:text-gray-100'
              : 'text-gray-500 dark:text-gray-400'"
          >
            {{ p.label }}
          </p>
          <!-- The reason sits in the row that raises the question, not
               in a footnote at the bottom that has to name the protocol
               again to be understood. -->
          <p
            v-if="!isSupported(p.key)"
            class="mt-0.5 text-[10px] leading-snug text-gray-500 dark:text-gray-400"
          >
            {{ reasonFor(p.key) }}
          </p>
        </div>

        <template v-if="isSupported(p.key)">
          <input
            :value="displayValue(p.key)"
            @input="onInput(p.key, ($event.target as HTMLInputElement).value)"
            type="text"
            inputmode="numeric"
            :placeholder="$t('components.mtu-override.inherit')"
            class="w-20 flex-shrink-0 rounded-md px-2 py-1 text-right font-mono text-sm
                   bg-white dark:bg-gray-900 text-gray-900 dark:text-white
                   placeholder-gray-400 dark:placeholder-gray-500
                   border focus:outline-none focus:ring-1"
            :class="isBad(p.key)
              ? 'border-danger-500 focus:border-danger-500 focus:ring-danger-500'
              : 'border-gray-300 dark:border-gray-600 focus:border-primary-500 focus:ring-primary-500'"
          />
          <!-- Held in the layout when empty so the numbers do not jump
               sideways as a field is cleared. -->
          <button
            @click="clear(p.key)"
            class="flex-shrink-0 p-0.5 text-gray-500 hover:text-danger-500 transition-colors"
            :class="displayValue(p.key) === '' ? 'invisible' : ''"
            :disabled="displayValue(p.key) === ''"
            :title="$t('components.mtu-override.clear')"
          >
            <XMarkIcon class="w-4 h-4" />
          </button>
        </template>
        <MinusCircleIcon v-else class="w-4 h-4 flex-shrink-0 text-gray-400 dark:text-gray-600" />
      </div>
    </div>

    <!-- One line, not a stack of three. The range is the actionable
         part, so it is what the footer carries. -->
    <p
      class="mt-2 text-[10px]"
      :class="invalidKeys.length ? 'text-danger-500' : 'text-gray-500'"
    >
      {{ invalidKeys.length
        ? $t('components.mtu-override.out-of-range', { min: bounds.min, max: bounds.max })
        : $t('components.mtu-override.hint', { min: bounds.min, max: bounds.max }) }}
    </p>

    <!-- Detect: measures the live tunnel with DF-set pings. Only
         offered where it can mean something, i.e. while connected. -->
    <div v-if="showProbe" class="mt-3 pt-3 border-t border-gray-200 dark:border-white/[0.08]">
      <div class="flex items-center gap-2 flex-wrap">
        <button
          @click="runProbe"
          :disabled="probing || !connected"
          class="inline-flex items-center gap-1.5 px-3 py-1.5 text-xs font-medium rounded-md
                 border border-gray-300 dark:border-gray-600
                 text-gray-700 dark:text-gray-200 hover:border-primary-500 hover:text-primary-500
                 disabled:opacity-40 disabled:cursor-not-allowed transition-colors"
        >
          <ArrowPathIcon v-if="probing" class="w-3.5 h-3.5 animate-spin" />
          <ScaleIcon v-else class="w-3.5 h-3.5" />
          {{ probing ? $t('components.mtu-override.probing') : $t('components.mtu-override.detect') }}
        </button>
        <span v-if="!connected" class="text-[10px] text-gray-500">
          {{ $t('components.mtu-override.probe-needs-connection') }}
        </span>
      </div>

      <!-- The outcome as one tinted card, so a measurement reads as an
           answer rather than as more grey caption text under the
           fields. -->
      <div
        v-if="probeResult"
        class="mt-2 rounded-lg p-2.5"
        :class="probeResult.success
          ? 'bg-primary-500/10 dark:bg-primary-500/[0.12]'
          : 'bg-danger-500/10'"
      >
        <div class="flex items-start gap-2">
          <CheckCircleIcon v-if="probeResult.success" class="w-4 h-4 flex-shrink-0 text-primary-600 dark:text-primary-400" />
          <ExclamationTriangleIcon v-else class="w-4 h-4 flex-shrink-0 text-danger-500" />
          <div class="min-w-0">
            <template v-if="probeResult.success">
              <p class="text-xs leading-snug text-gray-700 dark:text-gray-200">
                {{ $t('components.mtu-override.probe-result', {
                  mtu: probeResult.mtu,
                  protocol: labelFor(probeResult.protocol),
                }) }}
              </p>
              <p
                v-if="probeResult.limited_by_interface"
                class="mt-1 text-[10px] leading-snug text-warning-600 dark:text-warning-500"
              >
                {{ $t('components.mtu-override.probe-limited') }}
              </p>
              <button
                v-if="isSupported(probeResult.protocol)"
                @click="applyProbe"
                class="mt-2 px-2.5 py-1 text-xs font-medium rounded-md border border-primary-500
                       text-primary-600 dark:text-primary-400 hover:bg-primary-500 hover:text-white
                       transition-colors"
              >
                {{ $t('components.mtu-override.probe-apply', {
                  mtu: probeResult.mtu,
                  protocol: labelFor(probeResult.protocol),
                }) }}
              </button>
            </template>
            <p v-else class="text-xs leading-snug text-gray-700 dark:text-gray-200">
              {{ probeReasonText }}
            </p>
          </div>
        </div>
      </div>
    </div>
  </div>
</template>

<script setup lang="ts">
import { ref, computed, onMounted } from 'vue'
import { useI18n } from 'vue-i18n'
import {
  XMarkIcon,
  MinusCircleIcon,
  CheckCircleIcon,
  ExclamationTriangleIcon,
  ArrowPathIcon,
  ScaleIcon,
} from '@heroicons/vue/24/outline'
import ProtocolIcon from './ProtocolIcon.vue'
import { GetMtuBounds, GetMtuOverrideSupport, ProbeMTU } from '../../wailsjs/go/main/App'

const props = withDefaults(defineProps<{
  modelValue: Record<string, number> | null | undefined
  // Whether to offer the "Detect MTU" control. Off by default so the
  // pool/connection modals can opt in explicitly.
  showProbe?: boolean
  // Whether a tunnel is currently up — the probe is meaningless
  // without one, because the echo would travel over the physical link.
  connected?: boolean
}>(), {
  showProbe: false,
  connected: false,
})

const emit = defineEmits<{
  (e: 'update:modelValue', v: Record<string, number>): void
}>()

const { t } = useI18n()

// Brand names, not translatable strings — these are product names and
// read identically in all six locales.
const protocols = [
  { key: 'amneziawg', label: 'AmneziaWG' },
  { key: 'wireguard', label: 'WireGuard' },
  { key: 'openvpn', label: 'OpenVPN' },
  { key: 'ipsec', label: 'IPSec' },
]

// Bounds come from the backend so the two numbers cannot drift from
// the Go constants (MTUMin is the IPv6 minimum link MTU, not a taste).
const bounds = ref<{ min: number; max: number }>({ min: 1280, max: 1500 })
const support = ref<Array<{ protocol: string; supported: boolean; reason?: string }>>([])

// Raw per-protocol text, so a half-typed "13" does not get discarded
// as out-of-range on every keystroke while the user is still typing.
const drafts = ref<Record<string, string>>({})

const probing = ref(false)
const probeResult = ref<any>(null)

onMounted(async () => {
  try {
    bounds.value = await GetMtuBounds() as any
  } catch { /* keep the defaults */ }
  try {
    support.value = await GetMtuOverrideSupport() as any[]
  } catch {
    support.value = []
  }
})

function labelFor(key: string): string {
  return protocols.find(p => p.key === key)?.label || key
}

function isSupported(key: string): boolean {
  const row = support.value.find(s => s.protocol === key)
  // Unknown (backend not reachable yet) is treated as supported —
  // better to let the user type than to lock a field on a transient
  // IPC failure.
  return row ? row.supported : true
}

function reasonFor(key: string): string {
  const row = support.value.find(s => s.protocol === key)
  if (!row || row.supported || !row.reason) return ''
  return t('components.mtu-override.reason.' + row.reason)
}

function displayValue(key: string): string {
  if (key in drafts.value) return drafts.value[key]
  const v = props.modelValue?.[key]
  return v && v > 0 ? String(v) : ''
}

function isOutOfRange(raw: string): boolean {
  const s = raw.trim()
  if (s === '') return false
  const n = Number(s)
  return !Number.isInteger(n) || n < bounds.value.min || n > bounds.value.max
}

// Values that are present but outside the accepted range — never
// silently clamped, because clamping hides typos.
const invalidKeys = computed(() =>
  protocols.map(p => p.key).filter(k => isOutOfRange(displayValue(k)))
)

function isBad(key: string): boolean {
  return isOutOfRange(displayValue(key))
}

function onInput(key: string, raw: string) {
  // Digits only — the field is inputmode-numeric, but a paste can
  // still deliver anything.
  drafts.value = { ...drafts.value, [key]: raw.replace(/\D/g, '').slice(0, 5) }
  emitMap()
}

function clear(key: string) {
  drafts.value = { ...drafts.value, [key]: '' }
  emitMap()
}

// Build the map the backend expects: only in-range integers survive.
// Out-of-range entries are omitted, which reads as "inherit" — the red
// field border and footer tell the user their number was not accepted,
// so nothing is lost silently.
function emitMap() {
  const out: Record<string, number> = {}
  for (const p of protocols) {
    const raw = displayValue(p.key).trim()
    if (raw === '' || isOutOfRange(raw)) continue
    out[p.key] = Number(raw)
  }
  emit('update:modelValue', out)
}

const probeReasonText = computed(() => {
  const r = probeResult.value?.reason
  if (!r) return ''
  return t('components.mtu-override.reason.' + r)
})

async function runProbe() {
  probing.value = true
  probeResult.value = null
  try {
    probeResult.value = await ProbeMTU() as any
  } catch (e) {
    probeResult.value = { success: false, reason: 'mtu_probe_failed' }
  } finally {
    probing.value = false
  }
}

function applyProbe() {
  const r = probeResult.value
  if (!r?.success || !r.protocol) return
  drafts.value = { ...drafts.value, [r.protocol]: String(r.mtu) }
  emitMap()
}
</script>
