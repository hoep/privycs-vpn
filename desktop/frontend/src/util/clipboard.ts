import { ClipboardSetText } from '../../wailsjs/runtime/runtime'

// Copies text and reports whether that worked, so the caller never claims a
// copy that did not happen. The native clipboard comes first: the browser API
// is missing in older WebViews.
export async function copyText(text: string): Promise<boolean> {
  try {
    if (await ClipboardSetText(text)) return true
  } catch {}
  try {
    await navigator.clipboard.writeText(text)
    return true
  } catch {
    return false
  }
}
