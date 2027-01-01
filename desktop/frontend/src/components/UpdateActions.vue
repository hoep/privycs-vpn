<template>
  <!-- Buttons, progress and error of an update. Used by the notice at the top
       and by Settings > About. -->
  <div class="space-y-2">
    <p v-if="update.state?.error" class="text-xs text-red-500">{{ $t(`update.errors.${update.state.error}`) }}</p>
    <template v-if="update.installing">
      <p class="text-xs">{{ $t(`update.${update.state?.phase}`, { percent: update.state?.progress ?? 0 }) }}</p>
      <div v-if="update.state?.phase === 'downloading'" class="h-1 rounded bg-gray-300 dark:bg-gray-700 overflow-hidden">
        <div class="h-full bg-primary-500" :style="{ width: `${update.state?.progress ?? 0}%` }" />
      </div>
    </template>
    <template v-else-if="confirming">
      <p class="text-xs">{{ $t('update.confirm-text') }}</p>
      <div class="flex gap-2">
        <button class="btn-primary px-3 py-1 text-xs" @click="start">{{ $t('update.confirm-button') }}</button>
        <button class="btn-secondary px-3 py-1 text-xs" @click="confirming = false">{{ $t('update.cancel') }}</button>
      </div>
    </template>
    <template v-else-if="update.available">
      <p v-if="linux" class="text-xs">{{ $t('update.linux-hint') }}</p>
      <div class="flex flex-wrap gap-2">
        <button v-if="update.state?.can_install" class="btn-primary px-3 py-1 text-xs" @click="confirming = true">{{ $t('update.install') }}</button>
        <button
          v-if="!update.state?.can_install || update.state?.error === 'install_failed'"
          class="btn-secondary px-3 py-1 text-xs"
          @click="update.openDownload()"
        >{{ $t('update.download') }}</button>
        <button class="btn-secondary px-3 py-1 text-xs" @click="update.openChanges()">{{ $t('update.whats-new') }}</button>
        <slot />
      </div>
    </template>
  </div>
</template>

<script setup lang="ts">
import { computed, ref } from 'vue'
import { useUpdateStore } from '@/stores/update'

const update = useUpdateStore()
const confirming = ref(false)
const linux = computed(() => update.state?.platform === 'linux')
function start() {
  confirming.value = false
  update.install()
}
</script>
