<template>
  <div v-if="update.announce" class="px-4 pt-3">
    <div class="rounded-md border border-primary-500/40 bg-primary-500/10 px-3 py-2 space-y-2 text-gray-700 dark:text-gray-200" role="status">
      <p class="text-xs font-semibold">{{ $t('update.title', { version: update.available }) }}</p>
      <UpdateActions>
        <button class="px-2 py-1 text-xs text-gray-500" @click="update.postpone()">{{ $t('update.later') }}</button>
      </UpdateActions>
    </div>
  </div>
</template>

<script setup lang="ts">
import { onMounted } from 'vue'
import { useUpdateStore } from '@/stores/update'
import UpdateActions from '@/components/UpdateActions.vue'

const update = useUpdateStore()
onMounted(() => update.init())
</script>
