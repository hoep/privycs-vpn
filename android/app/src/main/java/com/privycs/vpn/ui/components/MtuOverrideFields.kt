package com.privycs.vpn.ui.components

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.unit.dp
import com.privycs.vpn.R
import com.privycs.vpn.data.models.VpnProtocol
import com.privycs.vpn.util.MtuOverride
import com.privycs.vpn.util.MtuProbe
import kotlinx.coroutines.launch

/**
 * Per-protocol MTU override editor, shared by the Edit-Connection
 * dialog, the Settings screen and the pool detail screen. All three
 * scopes edit the same shape and feed the same resolution chain in
 * PrivycsVpnService.resolveMtuOverride: pool > connection > global.
 *
 * Two details that are deliberate:
 *
 *  * An empty field means INHERIT, not 1420. The connect path leaves
 *    the config untouched for an absent value, so the gateway's own
 *    MTU (or the OS default) still wins. That is why the placeholder
 *    says inherit and why clearing a field is a first-class action.
 *
 *  * Out-of-range numbers are rejected, never clamped. Clamping hides
 *    typos, and a silently altered number is the last thing you want
 *    in a field people reach for when debugging.
 *
 * Unlike on Apple platforms, all four protocols are editable here:
 * strongSwan's Android frontend exposes VpnProfile.setMTU, so even
 * IPSec honours the value.
 *
 * @param value current map, protocol key -> MTU
 * @param onChange called with the cleaned map on every edit
 * @param showProbe whether to offer the "Detect MTU" button
 * @param connected whether a tunnel is up (the probe is meaningless
 *   without one — the echo would travel over the physical link)
 * @param activeProtocol the protocol currently carrying the tunnel,
 *   which is what a measurement would apply to
 */
@Composable
fun MtuOverrideFields(
    value: Map<String, Int>,
    onChange: (Map<String, Int>) -> Unit,
    showProbe: Boolean = false,
    connected: Boolean = false,
    activeProtocol: VpnProtocol? = null,
) {
    // Raw per-protocol text, so a half-typed "13" is not discarded as
    // out-of-range on every keystroke while the user is still typing.
    var drafts by remember {
        mutableStateOf(
            MtuOverride.PROTOCOLS.associateWith { key ->
                value[key]?.takeIf { it > 0 }?.toString() ?: ""
            }
        )
    }
    var probing by remember { mutableStateOf(false) }
    var probeResult by remember { mutableStateOf<MtuProbe.Result?>(null) }
    val scope = rememberCoroutineScope()

    // Brand names, not translatable strings — these read identically
    // in all six locales.
    val labels = mapOf(
        "amneziawg" to "AmneziaWG",
        "wireguard" to "WireGuard",
        "openvpn" to "OpenVPN",
        "ipsec" to "IPSec",
    )

    fun emit(next: Map<String, String>) {
        drafts = next
        val out = LinkedHashMap<String, Int>()
        for (key in MtuOverride.PROTOCOLS) {
            val n = next[key]?.trim()?.toIntOrNull() ?: continue
            if (MtuOverride.isValid(n)) out[key] = n
        }
        onChange(out)
    }

    val anyOutOfRange = MtuOverride.PROTOCOLS.any { key ->
        val raw = drafts[key]?.trim().orEmpty()
        raw.isNotEmpty() && (raw.toIntOrNull()?.let { !MtuOverride.isValid(it) } ?: true)
    }

    Column(modifier = Modifier.fillMaxWidth()) {
        for (key in MtuOverride.PROTOCOLS) {
            OutlinedTextField(
                value = drafts[key] ?: "",
                onValueChange = { raw ->
                    // Digits only — the keyboard is numeric but a
                    // hardware keyboard or paste can still deliver
                    // anything.
                    emit(drafts + (key to raw.filter { it.isDigit() }.take(5)))
                },
                label = { Text(labels[key] ?: key) },
                placeholder = { Text(stringResource(R.string.mtu_override_inherit)) },
                singleLine = true,
                keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Number),
                modifier = Modifier.fillMaxWidth()
            )
            Spacer(modifier = Modifier.height(6.dp))
        }

        Text(
            if (anyOutOfRange) {
                stringResource(R.string.mtu_override_out_of_range, MtuOverride.MIN, MtuOverride.MAX)
            } else {
                stringResource(R.string.mtu_override_hint, MtuOverride.MIN, MtuOverride.MAX)
            },
            style = MaterialTheme.typography.bodySmall,
            color = if (anyOutOfRange) MaterialTheme.colorScheme.error
            else MaterialTheme.colorScheme.onSurfaceVariant
        )

        if (showProbe) {
            Spacer(modifier = Modifier.height(8.dp))
            Row(verticalAlignment = Alignment.CenterVertically) {
                TextButton(
                    enabled = connected && !probing,
                    onClick = {
                        val protocolKey = activeProtocol?.let { MtuOverride.keyFor(it) }
                            ?: return@TextButton
                        probing = true
                        probeResult = null
                        scope.launch {
                            // 1.1.1.1 is the same default the
                            // tunnel-health monitor uses, so the probe
                            // measures the path the health check
                            // already relies on.
                            val r = MtuProbe.probe("1.1.1.1", protocolKey)
                            probeResult = r
                            probing = false
                        }
                    }
                ) {
                    if (probing) {
                        CircularProgressIndicator(modifier = Modifier.height(14.dp).width(14.dp))
                        Spacer(modifier = Modifier.width(8.dp))
                        Text(stringResource(R.string.mtu_override_probing))
                    } else {
                        Text(stringResource(R.string.mtu_override_detect))
                    }
                }
            }
            if (!connected) {
                Text(
                    stringResource(R.string.mtu_override_probe_needs_connection),
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant
                )
            }

            probeResult?.let { r ->
                Spacer(modifier = Modifier.height(4.dp))
                if (r.success) {
                    Text(
                        stringResource(
                            R.string.mtu_override_probe_result,
                            r.mtu, labels[r.protocol] ?: r.protocol
                        ),
                        style = MaterialTheme.typography.bodySmall
                    )
                    if (r.limitedByInterface) {
                        Text(
                            stringResource(R.string.mtu_override_probe_limited),
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.tertiary
                        )
                    }
                    TextButton(onClick = { emit(drafts + (r.protocol to r.mtu.toString())) }) {
                        Text(
                            stringResource(
                                R.string.mtu_override_probe_apply,
                                r.mtu, labels[r.protocol] ?: r.protocol
                            )
                        )
                    }
                } else {
                    Text(
                        mtuProbeReasonText(r.reason),
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.error
                    )
                }
            }
        }
    }
}

/**
 * Maps a probe reason key to localised text. The probe returns stable
 * keys rather than sentences, matching the service-layer rule that
 * every user-visible string resolves through a string resource.
 */
@Composable
private fun mtuProbeReasonText(reason: String): String = when (reason) {
    "mtu_probe_not_connected" -> stringResource(R.string.mtu_probe_not_connected)
    "mtu_probe_no_response" -> stringResource(R.string.mtu_probe_no_response)
    "mtu_probe_below_interface_mtu" -> stringResource(R.string.mtu_probe_below_interface_mtu)
    "mtu_probe_target_not_ip" -> stringResource(R.string.mtu_probe_target_not_ip)
    else -> stringResource(R.string.mtu_probe_failed)
}
