import { defineStore } from 'pinia'
import { computed, ref } from 'vue'
import { EventsOn, BrowserOpenURL } from '../../wailsjs/runtime/runtime'
import { CheckForUpdate, GetUpdateState, InstallUpdate } from '../../wailsjs/go/main/App'

export interface UpdateState {
  current_version: string
  available_version?: string
  can_install: boolean
  platform: string
  phase?: string
  progress: number
  error?: string
  checked_at?: string
}

const CHANGES_URL = 'https://www.privycs.com/docs/desktop-client'
const DOWNLOAD_URL = 'https://github.com/hoep/privycs-vpn/releases/latest'
const LATER_KEY = 'privycs-update-later'

// State of app updates. The backend checks, downloads and verifies; this only
// mirrors what it reports.
export const useUpdateStore = defineStore('update', () => {
  const state = ref<UpdateState | null>(null)
  const later = ref(localStorage.getItem(LATER_KEY) || '')
  const busy = computed(() => !!state.value?.phase)
  const installing = computed(() => busy.value && state.value?.phase !== 'checking')
  const available = computed(() => state.value?.available_version || '')
  // "Later" hides one version; the next one is announced again.
  const announce = computed(() =>
    installing.value || (!!available.value && later.value !== available.value))

  async function init() {
    EventsOn('update:state', (s: UpdateState) => { state.value = s })
    state.value = await GetUpdateState()
  }
  async function check() { state.value = await CheckForUpdate() }
  function postpone() {
    later.value = available.value
    localStorage.setItem(LATER_KEY, later.value)
  }
  const install = () => InstallUpdate()
  const openChanges = () => BrowserOpenURL(CHANGES_URL)
  const openDownload = () => BrowserOpenURL(DOWNLOAD_URL)

  return { state, busy, installing, available, announce, init, check, postpone, install, openChanges, openDownload }
})
