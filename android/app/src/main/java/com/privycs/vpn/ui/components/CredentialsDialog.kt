package com.privycs.vpn.ui.components

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Lock
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Checkbox
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import com.privycs.vpn.PrivycsApp
import com.privycs.vpn.R
import com.privycs.vpn.config.OvpnCredentials
import com.privycs.vpn.data.models.VpnProtocol
import com.privycs.vpn.service.OvpnLogin
import com.privycs.vpn.service.VpnServiceManager
import com.privycs.vpn.util.EventNotifier
import kotlinx.coroutines.launch

/** True when the profile asks for a user name and password, saved or not. */
fun wantsLogin(protocol: VpnProtocol, content: String) =
    protocol == VpnProtocol.OPENVPN && OvpnCredentials.split(content).second.needed

/**
 * User name and password for OpenVPN. The service says when they are needed,
 * whoever started the connect.
 */
@Composable
fun CredentialsDialog() {
    val login = PrivycsApp.instance.ovpnLogin
    val request = login.request.collectAsState().value ?: return
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    var user by remember(request) { mutableStateOf(request.username) }
    var pass by remember(request) { mutableStateOf("") }
    var save by remember(request) { mutableStateOf(true) }
    var failed by remember(request) { mutableStateOf(false) }

    AlertDialog(
        onDismissRequest = { login.dismiss() },
        title = { Text(stringResource(R.string.credentials_title)) },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Text(
                    stringResource(
                        if (request.poolId != null) R.string.credentials_intro_pool else R.string.credentials_intro,
                        request.name,
                    ),
                )
                if (request.rejected || failed) {
                    Text(
                        stringResource(if (failed) R.string.credentials_save_failed else R.string.credentials_rejected),
                        color = MaterialTheme.colorScheme.error,
                    )
                }
                OutlinedTextField(
                    value = user,
                    onValueChange = { user = it },
                    label = { Text(stringResource(R.string.credentials_username)) },
                    singleLine = true,
                    keyboardOptions = KeyboardOptions(
                        capitalization = KeyboardCapitalization.None,
                        autoCorrectEnabled = false,
                    ),
                    modifier = Modifier.fillMaxWidth(),
                )
                OutlinedTextField(
                    value = pass,
                    onValueChange = { pass = it },
                    label = { Text(stringResource(R.string.credentials_password)) },
                    singleLine = true,
                    visualTransformation = PasswordVisualTransformation(),
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Password),
                    modifier = Modifier.fillMaxWidth(),
                )
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    modifier = Modifier.toggleable(save, role = Role.Checkbox) { save = it },
                ) {
                    Checkbox(checked = save, onCheckedChange = null)
                    Text(" " + stringResource(R.string.credentials_save))
                }
            }
        },
        confirmButton = {
            TextButton(
                enabled = OvpnCredentials.valid(user, pass),
                onClick = {
                    scope.launch {
                        failed = !store(request, if (save) user else "", if (save) pass else "")
                        if (failed) return@launch
                        val manager = VpnServiceManager.getInstance(context.applicationContext)
                        login.answer(request, user, pass, save)
                        EventNotifier.credentialsCleared(context)
                        if (request.connect) {
                            manager.connect(if (request.poolId == null) request.connectionId else null)
                        }
                    }
                },
            ) {
                Text(stringResource(if (request.connect) R.string.credentials_connect else R.string.connections_save))
            }
        },
        dismissButton = {
            TextButton(onClick = { login.dismiss() }) { Text(stringResource(R.string.connections_cancel)) }
        },
    )
}

/** Opens the dialog to change saved credentials. */
@Composable
fun EditCredentialsButton(
    poolId: String?, connectionId: String, configId: String, name: String, content: String, size: Dp = 48.dp,
) {
    IconButton(
        onClick = {
            val login = PrivycsApp.instance.ovpnLogin
            val known = login.fill(poolId ?: configId, VpnProtocol.OPENVPN, content)
            login.ask(
                OvpnLogin.Request(
                    poolId, connectionId, configId, name,
                    username = OvpnCredentials.split(known).second.user, connect = false,
                ),
                automatic = false,
            )
        },
        modifier = Modifier.size(size),
    ) {
        Icon(
            Icons.Filled.Lock,
            contentDescription = stringResource(R.string.credentials_edit),
            modifier = Modifier.size(18.dp),
            tint = MaterialTheme.colorScheme.onSurfaceVariant,
        )
    }
}

/** Rewrites the stored profiles. An empty user removes saved credentials. */
private suspend fun store(request: OvpnLogin.Request, user: String, pass: String): Boolean {
    val app = PrivycsApp.instance
    if (request.poolId != null) {
        val pool = app.poolRepository.get(request.poolId) ?: return false
        return app.poolRepository.update(
            pool.copy(
                members = pool.members.map { m ->
                    if (!wantsLogin(m.config.protocol, m.config.configContent)) return@map m
                    m.copy(config = m.config.copy(configContent = OvpnCredentials.with(m.config.configContent, user, pass)))
                }.toMutableList(),
            ),
        )
    }
    val old = app.connectionRepository.getById(request.connectionId)
        ?.getConfigById(request.configId)?.configContent ?: return false
    val new = OvpnCredentials.with(old, user, pass)
    return new == old || app.connectionRepository.replaceConfigContent(request.connectionId, request.configId, old, new)
}
