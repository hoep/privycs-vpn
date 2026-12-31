<template>
  <!-- User name and password for OpenVPN. The backend says when they are
       needed, whoever started the connect. -->
  <Teleport to="body">
    <div v-if="request" class="fixed inset-0 z-50 flex items-center justify-center bg-black/60 p-4" @keydown.esc="cancel">
      <form class="card w-full max-w-sm p-4 space-y-3" autocomplete="off" @submit.prevent="submit">
        <h2 class="text-sm font-semibold text-gray-900 dark:text-white">{{ $t('credentials.title') }}</h2>
        <p class="text-xs text-gray-500 dark:text-gray-400">
          {{ $t(request.kind === 'pool' ? 'credentials.intro-pool' : 'credentials.intro', { name: request.name }) }}
        </p>
        <p v-if="request.rejected" class="text-xs text-red-500">{{ $t('errors.credentials_rejected') }}</p>
        <p v-if="failed" class="text-xs text-red-500">{{ $t('credentials.save-failed') }}</p>
        <label class="block text-xs text-gray-600 dark:text-gray-300">
          {{ $t('credentials.username') }}
          <input v-model="username" v-focus="!request.username" type="text" autocapitalize="off" spellcheck="false" :class="field" />
        </label>
        <label class="block text-xs text-gray-600 dark:text-gray-300">
          {{ $t('credentials.password') }}
          <input v-model="password" v-focus="!!request.username" type="password" :class="field" />
        </label>
        <label class="flex items-center gap-2 text-xs text-gray-600 dark:text-gray-300">
          <input v-model="save" type="checkbox" />
          {{ $t('credentials.save') }}
        </label>
        <div class="flex justify-end gap-2">
          <button type="button" class="px-3 py-1.5 text-xs text-gray-500" @click="cancel">{{ $t('credentials.cancel') }}</button>
          <button type="submit" class="btn-primary px-3 py-1.5 text-xs" :disabled="!username || busy">
            {{ $t(request.connect ? 'credentials.connect' : 'credentials.apply') }}
          </button>
        </div>
      </form>
    </div>
  </Teleport>
</template>

<script setup lang="ts">
import { computed, ref, watch } from 'vue'
import { useI18n } from 'vue-i18n'
import { useVpnStore } from '@/stores/vpn'
import { usePoolStore } from '@/stores/pool'
import { CancelCredentials, SetCredentials, ShowNotification } from '../../wailsjs/go/main/App'

interface CredentialRequest {
  kind: string; id: string; config_id: string; name: string
  username: string; rejected: boolean; connect: boolean; auto: boolean
}

const field = 'mt-1 w-full bg-gray-50 dark:bg-gray-800 px-3 py-1.5 rounded text-xs border border-gray-200 dark:border-gray-700 focus:outline-none focus:ring-1 focus:ring-primary-500'
const vFocus = { mounted: (el: HTMLElement, b: { value: boolean }) => { if (b.value) el.focus() } }

const vpn = useVpnStore()
const pools = usePoolStore()
const { t } = useI18n()
const request = computed<CredentialRequest | null>(() => vpn.status?.credential_request ?? null)
const username = ref('')
const password = ref('')
const save = ref(true)
const busy = ref(false)
const failed = ref(false)

// The status arrives once a second; only a different request resets the form.
watch(() => JSON.stringify(request.value), () => {
  username.value = request.value?.username ?? ''
  password.value = ''
  save.value = true
  failed.value = false
  if (request.value?.auto) {
    ShowNotification(t('credentials.title'), t('credentials.notification', { name: request.value.name }))
  }
}, { immediate: true })

async function cancel() {
  await CancelCredentials()
  await vpn.fetchStatus()
}

async function submit() {
  const r = request.value
  if (!r || busy.value) return
  busy.value = true
  failed.value = false
  try {
    await SetCredentials(r.kind, r.id, r.config_id, username.value, password.value, save.value)
    password.value = ''
    await vpn.fetchStatus()
  } catch {
    failed.value = true
    return
  } finally {
    busy.value = false
  }
  if (!r.connect) return
  if (r.kind === 'pool') await pools.pickAndConnect().catch(vpn.showConnectError)
  else await vpn.connect()
  await vpn.fetchStatusQuietly()
}
</script>
