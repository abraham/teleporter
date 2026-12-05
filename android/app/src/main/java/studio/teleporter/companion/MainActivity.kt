package studio.teleporter.companion

import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.compose.runtime.CompositionLocalProvider
import androidx.lifecycle.lifecycleScope
import androidx.lifecycle.viewmodel.compose.viewModel
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import studio.teleporter.companion.ui.CompanionApp
import studio.teleporter.companion.ui.CompanionViewModel
import studio.teleporter.companion.ui.LocalAppIconLoader
import studio.teleporter.companion.ui.theme.TeleporterTheme

class MainActivity : ComponentActivity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        val container = (application as TeleporterApplication).container
        setContent {
            TeleporterTheme {
                CompositionLocalProvider(LocalAppIconLoader provides container.appIconLoader) {
                    val viewModel: CompanionViewModel = viewModel(
                        factory = CompanionViewModel.factory(container),
                    )
                    CompanionApp(viewModel = viewModel)
                }
            }
        }
    }

    override fun onResume() {
        super.onResume()
        val container = (application as TeleporterApplication).container
        lifecycleScope.launch(Dispatchers.IO) {
            container.packageReconciliationCoordinator.reconcileAndRefreshIfStale()
        }
    }
}
