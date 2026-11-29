<!--
  MtuOverrideFields — the per-protocol MTU override editor, shared by
  the Settings view (global), the connection modal (per connection) and
  the pool detail view (per pool). All three scopes edit the same shape
  (a protocol -> MTU map) and feed the same resolution chain in the Go
  backend: pool > connection > global.

  Two details that are deliberate rather than incidental:

  * An empty input means "inherit", not 1420. The backend leaves the
    config untouched for an absent value, so the gateway's own MTU (or
    the OS default) still wins. That is why the placeholder says
    inherit and why clearing the box is a first-class action.

  * IPSec cannot honour an MTU on every platform — macOS routes it
    through NEVPNManager, which exposes no MTU at all, and the Linux
    swanctl path is policy-based with no tunnel interface. The backend
    reports that per protocol via GetMtuOverrideSupport and the row is
    disabled with the reason spelled out. An input that silently does
    nothing would be worse than no input.
-->
<template>
  <div>
    <div class="space-y-2">
      <div
        v-for="p in protocols"
        :key="p.key"
        class="flex items-center gap-2"
      >
        <div class="flex items-center gap-1.5 w-32 flex-shrink-0">
          <ProtocolIcon :protocol="p.key" size="sm" />
          <span class="text-xs text-gray-700 dark:text-gray-300">{{ p.label }}</span>
        </div>
        <input
          :value="displayValue(p.key)"
          @input="onInput(p.key, ($event.target as HTMLInputElement).value)"
          type="number"
          inputmode="numeric"
          :min="bounds.min"
          :max="bounds.max"
          :disabled="!isSupported(p.key)"
          :placeholder="$t('components.mtu-override.inherit')"
          class="input flex-1 min-w-0 disabled:opacity-40 disabled:cursor-not-allowed"
          :title="isSupported(p.key) ? '' : reasonFor(p.key)"
        />
        <button
          v-if="displayValue(p.key) !== ''"
          @click="clear(p.key)"
          class="p-1 text-gray-500 hover:text-red-400 transition-colors flex-shrink-0"
          :title="$t('components.mtu-override.clear')"
        >
          <XMarkIcon class="w-4 h-4" />
        </button>
        <span v-else class="w-6 flex-shrink-0" />
      </div>
    </div>

    <!-- Per-protocol "not available here" notes, listed once below the
         rows rather than repeated per row. -->
    <p
      v-for="p in unsupported"
      :key="'note-' + p.key"
      class="mt-2 text-[10px] text-amber-600 dark:text-amber-500"
    >
      {{ p.label }}: {{ reasonFor(p.key) }}
    </p>

    <p v-if="invalidKeys.length" class="mt-2 text-[10px] text-red-400">
      {{ $t('components.mtu-override.out-of-range', { min: bounds.min, max: bounds.max }) }}
    </p>
    <p v-else class="mt-2 text-[10px] text-gray-500">
      {{ $t('components.mtu-override.hint', { min: bounds.min, max: bounds.max }) }}
    </p>

    <!-- Detect: measures the live tunnel with DF-set pings. Only
         offered where it can mean something, i.e. while connected. -->
    <div v-if="showProbe" class="mt-3 pt-3 border-t border-gray-200 dark:border-gray-700">
      <div class="flex items-center gap-2">
        <button
          @click="runProbe"
          :disabled="probing || !connected"
          class="px-3 py-1.5 text-xs font-medium rounded-md border border-gray-300 dark:border-gray-600
                 text-gray-700 dark:text-gray-200 hover:border-primary-500 hover:text-primary-500
                 disabled:opacity-40 disabled:cursor-not-allowed transition-colors"
        >
          {{ probing ? $t('components.mtu-override.probing') : $t('components.mtu-override.detect') }}
        </button>
        <span v-if="!connected" class="text-[10px] text-gray-500">
          {{ $t('components.mtu-override.probe-needs-connection') }}
        </span>
      </div>

      <div v-if="probeResult" class="mt-2">
        <template v-if="probeResult.success">
          <p class="text-xs text-gray-700 dark:text-gray-300">
            {{ $t('components.mtu-override.probe-result', {
              mtu: probeResult.mtu,
              protocol: labelFor(probeResult.protocol),
            }) }}
          </p>
          <p
            v-if="probeResult.limited_by_interface"
            class="mt-1 text-[10px] text-amber-600 dark:text-amber-500"
          >
            {{ $t('components.mtu-override.probe-limited') }}
          </p>
          <button
            v-if="isSupported(probeResult.protocol)"
            @click="applyProbe"
            class="mt-2 px-3 py-1.5 text-xs font-medium text-white bg-primary-600 hover:bg-primary-700 rounded-md"
          >
            {{ $t('components.mtu-override.probe-apply', {
              mtu: probeResult.mtu,
              protocol: labelFor(probeResult.protocol),
            }) }}
          </button>
        </template>
        <p v-else class="text-xs text-red-400">
          {{ probeReasonText }}
        </p>
      </div>
    </div>
  </div>
</template>

<script setup lang="ts">
import { ref, computed, onMounted } from 'vue'
import { useI18n } from 'vue-i18n'
import { XMarkIcon } from '@heroicons/vue/24/outline'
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

const unsupported = computed(() => protocols.filter(p => !isSupported(p.key)))

function displayValue(key: string): string {
  if (key in drafts.value) return drafts.value[key]
  const v = props.modelValue?.[key]
  return v && v > 0 ? String(v) : ''
}

// Values that are present but outside the accepted range. Shown as a
// single hint rather than per-field, and never silently clamped —
// clamping hides typos.
const invalidKeys = computed(() => {
  return Object.entries(drafts.value)
    .filter(([, raw]) => {
      const s = raw.trim()
      if (s === '') return false
      const n = Number(s)
      return !Number.isInteger(n) || n < bounds.value.min || n > bounds.value.max
    })
    .map(([k]) => k)
})

function onInput(key: string, raw: string) {
  drafts.value = { ...drafts.value, [key]: raw }
  emitMap()
}

function clear(key: string) {
  drafts.value = { ...drafts.value, [key]: '' }
  emitMap()
}

// Build the map the backend expects: only in-range integers survive.
// Out-of-range entries are omitted, which reads as "inherit" — the
// red hint above tells the user their number was not accepted, so
// nothing is lost silently.
function emitMap() {
  const out: Record<string, number> = {}
  for (const p of protocols) {
    const raw = displayValue(p.key).trim()
    if (raw === '') continue
    const n = Number(raw)
    if (!Number.isInteger(n) || n < bounds.value.min || n > bounds.value.max) continue
    out[p.key] = n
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
