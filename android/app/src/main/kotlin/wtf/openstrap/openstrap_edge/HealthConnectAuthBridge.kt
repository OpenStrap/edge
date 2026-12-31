package wtf.openstrap.openstrap_edge

import android.content.Context
import android.util.Log
import androidx.health.connect.client.HealthConnectClient
import androidx.health.connect.client.permission.HealthPermission
import androidx.health.connect.client.records.ActiveCaloriesBurnedRecord
import androidx.health.connect.client.records.BasalMetabolicRateRecord
import androidx.health.connect.client.records.ExerciseSessionRecord
import androidx.health.connect.client.records.HeartRateRecord
import androidx.health.connect.client.records.HeartRateVariabilityRmssdRecord
import androidx.health.connect.client.records.Record
import androidx.health.connect.client.records.RespiratoryRateRecord
import androidx.health.connect.client.records.RestingHeartRateRecord
import androidx.health.connect.client.records.SleepSessionRecord
import androidx.health.connect.client.records.StepsRecord
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlin.reflect.KClass

/**
 * Which record types this app may write, as Health Connect reports it. The
 * health plugin's own check also wants the READ grant, so it answers false for
 * a type that only has write access. Never prompts. Keys match HealthPermType.
 */
object HealthConnectAuthBridge {
    private const val TAG = "OpenStrapHealthAuth"
    private const val CHANNEL = "openstrap/health_auth"
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)

    private val records: Map<String, KClass<out Record>> = mapOf(
        "sleep" to SleepSessionRecord::class,
        "resting_hr" to RestingHeartRateRecord::class,
        "hrv" to HeartRateVariabilityRmssdRecord::class,
        "resp_rate" to RespiratoryRateRecord::class,
        "heart_rate" to HeartRateRecord::class,
        "active_energy" to ActiveCaloriesBurnedRecord::class,
        "basal_energy" to BasalMetabolicRateRecord::class,
        "steps" to StepsRecord::class,
        "workout" to ExerciseSessionRecord::class,
    )

    fun register(engine: FlutterEngine, context: Context) {
        val app = context.applicationContext
        MethodChannel(engine.dartExecutor.binaryMessenger, CHANNEL)
            .setMethodCallHandler { call, result ->
                if (call.method != "writeStatus") {
                    result.notImplemented()
                    return@setMethodCallHandler
                }
                val keys = call.argument<List<String>>("types").orEmpty()
                scope.launch {
                    result.success(withContext(Dispatchers.IO) { writeStatus(app, keys) })
                }
            }
    }

    /** Empty when the grants cannot be read, which Dart keeps as unknown. */
    @Suppress("TooGenericExceptionCaught")
    private suspend fun writeStatus(context: Context, keys: List<String>): List<Map<String, String>> {
        return try {
            if (HealthConnectClient.getSdkStatus(context) != HealthConnectClient.SDK_AVAILABLE) {
                return emptyList()
            }
            val granted = HealthConnectClient.getOrCreate(context)
                .permissionController.getGrantedPermissions()
            keys.mapNotNull { key ->
                val record = records[key] ?: return@mapNotNull null
                val ok = HealthPermission.getWritePermission(record) in granted
                mapOf("type" to key, "status" to if (ok) "authorized" else "denied")
            }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: Exception) {
            Log.e(TAG, "write grants read failed", error)
            emptyList()
        }
    }
}
