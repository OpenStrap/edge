package wtf.openstrap.openstrap_edge

import android.content.pm.ServiceInfo
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The watchdog, CDM and boot paths start the tracking service from the
 * background. On Android 14+ with "Nearby devices" revoked, startForeground
 * with the connectedDevice type throws, and a startForegroundService that never
 * reaches the foreground kills the process at its deadline. The start must be
 * refused up front in that state.
 */
class ConnectedDeviceTypeAllowedTest {
    private val connect = "android.permission.BLUETOOTH_CONNECT"
    private val scan = "android.permission.BLUETOOTH_SCAN"

    @Test
    fun android14WithoutBluetoothPermissionIsRefused() {
        assertFalse(EdgeTrackingService.connectedDeviceTypeAllowed(34) { false })
        assertFalse(EdgeTrackingService.connectedDeviceTypeAllowed(36) { false })
    }

    @Test
    fun android14WithEitherBluetoothPermissionIsAllowed() {
        assertTrue(EdgeTrackingService.connectedDeviceTypeAllowed(34) { it == connect })
        assertTrue(EdgeTrackingService.connectedDeviceTypeAllowed(34) { it == scan })
    }

    @Test
    fun olderReleasesHaveNoTypePrerequisite() {
        assertTrue(EdgeTrackingService.connectedDeviceTypeAllowed(33) { false })
        assertTrue(EdgeTrackingService.connectedDeviceTypeAllowed(26) { false })
    }

    @Test
    fun routeWithoutBluetoothRunsOnTheLocationTypeAlone() {
        val fine: (String) -> Boolean = { it == "android.permission.ACCESS_FINE_LOCATION" }
        assertTrue(EdgeTrackingService.startAllowed(34, withLocation = true, isGranted = fine))
        assertFalse(EdgeTrackingService.startAllowed(34, withLocation = false, isGranted = fine))
        assertFalse(EdgeTrackingService.startAllowed(34, withLocation = true) { false })
        val location = ServiceInfo.FOREGROUND_SERVICE_TYPE_LOCATION
        val device = ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE
        assertEquals(location, EdgeTrackingService.foregroundTypes(false, withLocation = true))
        assertEquals(location or device, EdgeTrackingService.foregroundTypes(true, withLocation = true))
        assertEquals(device, EdgeTrackingService.foregroundTypes(true, withLocation = false))
    }
}
