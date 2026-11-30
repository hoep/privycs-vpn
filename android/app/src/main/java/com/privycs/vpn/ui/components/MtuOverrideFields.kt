package com.privycs.vpn.ui.components

import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.CheckCircle
import androidx.compose.material.icons.filled.Clear
import androidx.compose.material.icons.filled.Straighten
import androidx.compose.material.icons.filled.Warning
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.LocalTextStyle
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.privycs.vpn.R
import com.privycs.vpn.data.models.VpnProtocol
import com.privycs.vpn.ui.theme.AmneziaWgIndigo
import com.privycs.vpn.ui.theme.FiraCodeFamily
import com.privycs.vpn.ui.theme.IpSecBlue
import com.privycs.vpn.ui.theme.OpenVpnOrange
import com.privycs.vpn.ui.theme.StatusConnected
import com.privycs.vpn.ui.theme.StatusWarning
import com.privycs.vpn.ui.theme.WireGuardRed
import com.privycs.vpn.util.MtuOverride
import com.privycs.vpn.util.MtuProbe
import kotlinx.coroutines.launch

/**
 * Per-protocol MTU override editor, shared by the Edit-Connection
 * dialog, the Settings screen and the pool detail screen. All three
 * scopes edit the same shape and feed the same resolution chain in
 * PrivycsVpnService.resolveMtuOverride: pool > connection > global.
 *
 * Three details that are deliberate:
 *
 *  * An empty field means INHERIT, not 1420. The connect path leaves
 *    the config untouched for an absent value, so the gateway's own
 *    MTU (or the OS default) still wins. That is why the placeholder
 *    says inherit and why clearing a field is a first-class action.
 *
 *  * Out-of-range numbers are rejected, never clamped. Clamping hides
 *    typos, and a silently altered number is the last thing you want
 *    in a field people reach for when debugging. The field that holds
 *    the rejected number is outlined in the error colour itself —
 *    with four of them, a message at the bottom leaves the user to
 *    work out which number it meant.
 *
 *  * The four protocols read as ONE control: a bordered panel with
 *    hairline dividers and the brand mark per row, rather than four
 *    full-width OutlinedTextFields stacked in a column. Same redesign
 *    as the Apple editor in v1.1.5.124, for the same reason — the old
 *    layout had no edges and no hierarchy, so it read as a debug form
 *    rather than a setting.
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

    fun emit(next: Map<String, String>) {
        drafts = next
        val out = LinkedHashMap<String, Int>()
        for (key in MtuOverride.PROTOCOLS) {
            val n = next[key]?.trim()?.toIntOrNull() ?: continue
            if (MtuOverride.isValid(n)) out[key] = n
        }
        onChange(out)
    }

    fun isBad(key: String): Boolean {
        val raw = drafts[key]?.trim().orEmpty()
        return raw.isNotEmpty() && (raw.toIntOrNull()?.let { !MtuOverride.isValid(it) } ?: true)
    }

    val anyOutOfRange = MtuOverride.PROTOCOLS.any { isBad(it) }

    Column(modifier = Modifier.fillMaxWidth()) {

        // ── The protocol panel ──────────────────────────────────────
        Surface(
            shape = RoundedCornerShape(12.dp),
            color = MaterialTheme.colorScheme.surfaceVariant.copy(alpha = 0.45f),
            border = BorderStroke(1.dp, MaterialTheme.colorScheme.outlineVariant),
            modifier = Modifier.fillMaxWidth()
        ) {
            Column {
                MtuOverride.PROTOCOLS.forEachIndexed { index, key ->
                    if (index > 0) {
                        HorizontalDivider(color = MaterialTheme.colorScheme.outlineVariant)
                    }
                    MtuProtocolRow(
                        protocolKey = key,
                        text = drafts[key] ?: "",
                        isError = isBad(key),
                        onTextChange = { raw ->
                            // Digits only — the keyboard is numeric but
                            // a hardware keyboard or paste can still
                            // deliver anything.
                            emit(drafts + (key to raw.filter { it.isDigit() }.take(5)))
                        },
                        onClear = { emit(drafts + (key to "")) },
                    )
                }
            }
        }

        // ── One footer line, not a stack of three ───────────────────
        Spacer(modifier = Modifier.height(6.dp))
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
            Spacer(modifier = Modifier.height(10.dp))
            Row(verticalAlignment = Alignment.CenterVertically) {
                OutlinedButton(
                    enabled = connected && !probing && activeProtocol != null,
                    onClick = {
                        val protocolKey = activeProtocol?.let { MtuOverride.keyFor(it) }
                            ?: return@OutlinedButton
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
                        CircularProgressIndicator(
                            strokeWidth = 2.dp,
                            modifier = Modifier.size(14.dp)
                        )
                        Spacer(modifier = Modifier.width(8.dp))
                        Text(stringResource(R.string.mtu_override_probing))
                    } else {
                        Icon(
                            imageVector = Icons.Filled.Straighten,
                            contentDescription = null,
                            modifier = Modifier.size(16.dp)
                        )
                        Spacer(modifier = Modifier.width(8.dp))
                        Text(stringResource(R.string.mtu_override_detect))
                    }
                }
            }
            if (!connected) {
                Spacer(modifier = Modifier.height(4.dp))
                Text(
                    stringResource(R.string.mtu_override_probe_needs_connection),
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant
                )
            }

            // ── The outcome as one tinted card, so a measurement reads
            //    as an answer rather than as more grey caption text
            //    under the fields. ─────────────────────────────────────
            probeResult?.let { r ->
                Spacer(modifier = Modifier.height(8.dp))
                val tint = if (r.success) StatusConnected else MaterialTheme.colorScheme.error
                Surface(
                    shape = RoundedCornerShape(10.dp),
                    color = tint.copy(alpha = 0.10f),
                    modifier = Modifier.fillMaxWidth()
                ) {
                    Column(modifier = Modifier.padding(10.dp)) {
                        Row(verticalAlignment = Alignment.Top) {
                            Icon(
                                imageVector = if (r.success) Icons.Filled.CheckCircle
                                else Icons.Filled.Warning,
                                contentDescription = null,
                                tint = tint,
                                modifier = Modifier.size(16.dp)
                            )
                            Spacer(modifier = Modifier.width(8.dp))
                            Column {
                                if (r.success) {
                                    Text(
                                        stringResource(
                                            R.string.mtu_override_probe_result,
                                            r.mtu, protocolLabel(r.protocol)
                                        ),
                                        style = MaterialTheme.typography.bodySmall
                                    )
                                    if (r.limitedByInterface) {
                                        Spacer(modifier = Modifier.height(4.dp))
                                        Text(
                                            stringResource(R.string.mtu_override_probe_limited),
                                            style = MaterialTheme.typography.bodySmall,
                                            color = StatusWarning
                                        )
                                    }
                                } else {
                                    Text(
                                        mtuProbeReasonText(r.reason),
                                        style = MaterialTheme.typography.bodySmall
                                    )
                                }
                            }
                        }
                        if (r.success) {
                            Spacer(modifier = Modifier.height(8.dp))
                            OutlinedButton(
                                onClick = { emit(drafts + (r.protocol to r.mtu.toString())) }
                            ) {
                                Text(
                                    stringResource(
                                        R.string.mtu_override_probe_apply,
                                        r.mtu, protocolLabel(r.protocol)
                                    )
                                )
                            }
                        }
                    }
                }
            }
        }
    }
}

/**
 * One protocol row: brand mark, name, a compact right-aligned number
 * box and a clear button. The box is a BasicTextField rather than an
 * OutlinedTextField because the Material text field reserves 56dp of
 * height for a floating label this row does not want — four of them
 * is what made the old editor a column of boxes.
 */
@Composable
private fun MtuProtocolRow(
    protocolKey: String,
    text: String,
    isError: Boolean,
    onTextChange: (String) -> Unit,
    onClear: () -> Unit,
) {
    val borderColor = if (isError) MaterialTheme.colorScheme.error
    else MaterialTheme.colorScheme.outlineVariant
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .padding(start = 12.dp, end = 6.dp, top = 8.dp, bottom = 8.dp),
        verticalAlignment = Alignment.CenterVertically
    ) {
        Icon(
            painter = painterResource(protocolDrawable(protocolKey)),
            contentDescription = null,
            tint = protocolColor(protocolKey),
            modifier = Modifier.size(18.dp)
        )
        Spacer(modifier = Modifier.width(10.dp))
        Text(
            protocolLabel(protocolKey),
            style = MaterialTheme.typography.bodyMedium,
            fontWeight = FontWeight.Medium,
            modifier = Modifier.weight(1f)
        )

        Box(
            modifier = Modifier
                .width(78.dp)
                .background(MaterialTheme.colorScheme.surface, RoundedCornerShape(8.dp))
                .border(1.dp, borderColor, RoundedCornerShape(8.dp))
                .padding(horizontal = 8.dp, vertical = 7.dp)
        ) {
            if (text.isEmpty()) {
                Text(
                    stringResource(R.string.mtu_override_inherit),
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                    modifier = Modifier.fillMaxWidth(),
                    textAlign = TextAlign.End
                )
            }
            BasicTextField(
                value = text,
                onValueChange = onTextChange,
                singleLine = true,
                keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Number),
                textStyle = LocalTextStyle.current.copy(
                    fontFamily = FiraCodeFamily,
                    fontSize = 14.sp,
                    textAlign = TextAlign.End,
                    color = MaterialTheme.colorScheme.onSurface
                ),
                cursorBrush = SolidColor(MaterialTheme.colorScheme.primary),
                modifier = Modifier.fillMaxWidth()
            )
        }

        // Held in the layout when empty so the numbers do not jump
        // sideways as a field is cleared.
        IconButton(
            onClick = onClear,
            enabled = text.isNotEmpty(),
            modifier = Modifier
                .size(32.dp)
                .alpha(if (text.isEmpty()) 0f else 1f)
        ) {
            Icon(
                imageVector = Icons.Filled.Clear,
                contentDescription = stringResource(R.string.mtu_override_clear),
                tint = MaterialTheme.colorScheme.onSurfaceVariant,
                modifier = Modifier.size(16.dp)
            )
        }
    }
}

/**
 * Brand names, not translatable strings — these read identically in
 * all six locales.
 */
private fun protocolLabel(key: String): String = when (key) {
    "amneziawg" -> "AmneziaWG"
    "wireguard" -> "WireGuard"
    "openvpn" -> "OpenVPN"
    "ipsec" -> "IPSec"
    else -> key
}

/** Same brand drawables the Connect screen's protocol badges use. */
private fun protocolDrawable(key: String): Int = when (key) {
    "amneziawg" -> R.drawable.ic_protocol_amneziawg
    "wireguard" -> R.drawable.ic_protocol_wireguard
    "openvpn" -> R.drawable.ic_protocol_openvpn
    else -> R.drawable.ic_protocol_strongswan
}

/** Same brand colours the Connect screen's protocol badges use. */
private fun protocolColor(key: String): Color = when (key) {
    "amneziawg" -> AmneziaWgIndigo
    "wireguard" -> WireGuardRed
    "openvpn" -> OpenVpnOrange
    else -> IpSecBlue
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
