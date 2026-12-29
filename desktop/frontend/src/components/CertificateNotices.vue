<template>
  <!-- Client certificates that need the user: ending soon, ended, or refused
       by the gateway. The backend sends stable keys and a date only. -->
  <div v-if="visible.length" class="px-4 pt-3 space-y-2">
    <div
      v-for="n in visible"
      :key="keyOf(n)"
      class="flex items-start gap-2 rounded-md border border-amber-500/40 bg-amber-500/10 px-3 py-2 text-xs text-amber-700 dark:text-amber-300"
    >
      <span class="flex-1">
        <span class="font-semibold">{{ n.name }} ({{ n.protocol === 'ipsec' ? 'IPSec' : 'OpenVPN' }})</span>
        {{ $t(`certificates.${n.kind}`, { date: formatDate(n.expires_at) }) }}
      </span>
      <button :aria-label="$t('certificates.dismiss')" :title="$t('certificates.dismiss')" @click="hide(n)">✕</button>
    </div>
  </div>
</template>

<script setup lang="ts">
import { computed, ref } from 'vue'
import { useI18n } from 'vue-i18n'
import { useVpnStore } from '@/stores/vpn'

interface Notice { kind: string; name: string; protocol: string; expires_at: string }

const vpn = useVpnStore()
const { locale } = useI18n()

// Hidden until the app restarts or the notice changes.
const hidden = ref<string[]>([])
const keyOf = (n: Notice) => [n.kind, n.name, n.protocol, n.expires_at].join('|')
const visible = computed<Notice[]>(() =>
  ((vpn.status as any)?.certificate_notices ?? []).filter((n: Notice) => !hidden.value.includes(keyOf(n))))
const hide = (n: Notice) => hidden.value.push(keyOf(n))
const formatDate = (iso: string) => new Date(iso).toLocaleDateString(locale.value)
</script>
