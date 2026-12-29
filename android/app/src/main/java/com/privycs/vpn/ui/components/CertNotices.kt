package com.privycs.vpn.ui.components

import android.content.Context
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Close
import androidx.compose.material3.Card
import androidx.compose.material3.CardDefaults
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import com.privycs.vpn.PrivycsApp
import com.privycs.vpn.R
import com.privycs.vpn.certs.CertRenewer
import java.text.DateFormat
import java.util.Date

fun certDate(expiresAt: Long): String = DateFormat.getDateInstance(DateFormat.MEDIUM).format(Date(expiresAt))

fun certNoticeText(context: Context, notice: CertRenewer.Notice): String = context.getString(
    when (notice.kind) {
        CertRenewer.Kind.EXPIRING -> R.string.cert_notice_expiring
        CertRenewer.Kind.EXPIRED -> R.string.cert_notice_expired
        CertRenewer.Kind.AUTH_FAILED -> R.string.cert_notice_auth_failed
        CertRenewer.Kind.ACCESS_DENIED -> R.string.cert_notice_access_denied
        CertRenewer.Kind.NOT_FOUND -> R.string.cert_notice_not_found
    },
    certDate(notice.expiresAt),
)

/** Client certificates that need the user. Shows nothing when all is well. */
@Composable
fun CertNotices(modifier: Modifier = Modifier) {
    val notices by PrivycsApp.instance.certRenewer.notices.collectAsState()
    val context = LocalContext.current
    // Until the app restarts or the notice changes.
    var hidden by remember { mutableStateOf(emptySet<CertRenewer.Notice>()) }
    Column(modifier = modifier) {
        // A screen full of cards would hide the app; the first ones are the most urgent.
        for (notice in notices.filterNot { it in hidden }.take(3)) {
            Card(
                modifier = Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 4.dp),
                colors = CardDefaults.cardColors(containerColor = MaterialTheme.colorScheme.errorContainer),
            ) {
                Row {
                Column(modifier = Modifier.weight(1f).padding(12.dp)) {
                    Text(
                        text = "${notice.name} (${notice.protocol.label})",
                        style = MaterialTheme.typography.labelLarge,
                        fontWeight = FontWeight.SemiBold,
                        color = MaterialTheme.colorScheme.onErrorContainer,
                    )
                    Text(
                        text = certNoticeText(context, notice),
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onErrorContainer,
                    )
                }
                IconButton(onClick = { hidden = hidden + notice }) {
                    Icon(
                        Icons.Default.Close,
                        contentDescription = stringResource(R.string.cert_notice_dismiss),
                        tint = MaterialTheme.colorScheme.onErrorContainer,
                    )
                }
                }
            }
        }
    }
}
