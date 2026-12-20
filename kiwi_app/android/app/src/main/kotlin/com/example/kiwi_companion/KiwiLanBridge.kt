package com.example.kiwi_companion

import android.content.Context
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.os.Build
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import java.net.Inet4Address

/** Foreground discovery provides routing information, never trust or credentials. */
class KiwiLanBridge(context: Context, messenger: BinaryMessenger) {
    private val connectivity = context.getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
    private val nsd = context.getSystemService(Context.NSD_SERVICE) as NsdManager
    private val methods = MethodChannel(messenger, "kiwi/lan_discovery")
    private val events = EventChannel(messenger, "kiwi/lan_network")
    private val main = Handler(Looper.getMainLooper())
    private var sink: EventChannel.EventSink? = null
    private var callback: ConnectivityManager.NetworkCallback? = null
    private var registration: NsdManager.RegistrationListener? = null
    private var generation = 0

    private fun wifiAddress(): String? {
        val network = connectivity.activeNetwork ?: return null
        val caps = connectivity.getNetworkCapabilities(network) ?: return null
        if (!caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI)) return null
        val addresses = connectivity.getLinkProperties(network)?.linkAddresses ?: return null
        return addresses.map { it.address }.filterIsInstance<Inet4Address>()
            .firstOrNull { a ->
                val b = a.address.map { it.toInt() and 255 }
                b[0] == 10 || (b[0] == 172 && b[1] in 16..31) || (b[0] == 192 && b[1] == 168)
            }?.hostAddress
    }

    private fun wifiNetwork(): Map<String, String>? {
        val network = connectivity.activeNetwork ?: return null
        val address = wifiAddress() ?: return null
        if (network != connectivity.activeNetwork) return null
        return mapOf("address" to address, "networkId" to network.toString())
    }

    fun setup() {
        methods.setMethodCallHandler { call, result ->
            when (call.method) {
                "wifiAddress" -> result.success(wifiAddress())
                "wifiNetwork" -> result.success(wifiNetwork())
                "advertise" -> {
                    val port = call.argument<Int>("port")
                    val address = call.argument<String>("address")
                    val networkId = call.argument<String>("networkId")
                    val current = wifiNetwork()
                    if (port == null || port !in 1..65535 || address == null || networkId == null ||
                        current?.get("address") != address || current?.get("networkId") != networkId) {
                        result.error("NETWORK_CHANGED", "The active Wi-Fi address changed.", null)
                        return@setMethodCallHandler
                    }
                    stopAdvertising()
                    val request = ++generation
                    val info = NsdServiceInfo().apply {
                        serviceName = "Kiwi-Companion"
                        serviceType = "_kiwi-pet._tcp."
                        setPort(port)
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                            setNetwork(connectivity.activeNetwork)
                        }
                    }
                    val listener = object : NsdManager.RegistrationListener {
                        override fun onServiceRegistered(serviceInfo: NsdServiceInfo) {
                            main.post {
                                val currentNetwork = wifiNetwork()
                                if (request != generation || currentNetwork?.get("address") != address ||
                                    currentNetwork?.get("networkId") != networkId) {
                                    try { nsd.unregisterService(this) } catch (_: Exception) {}
                                    result.error("NETWORK_CHANGED", "The active Wi-Fi address changed.", null)
                                } else {
                                    result.success(serviceInfo.serviceName)
                                }
                            }
                        }
                        override fun onRegistrationFailed(serviceInfo: NsdServiceInfo, errorCode: Int) {
                            main.post { if (request == generation) registration = null; result.error("NSD_FAILED", "Service registration failed ($errorCode).", null) }
                        }
                        override fun onServiceUnregistered(serviceInfo: NsdServiceInfo) {
                            main.post { if (request == generation) sink?.error("NSD_LOST", "LAN advertisement stopped unexpectedly.", null) }
                        }
                        override fun onUnregistrationFailed(serviceInfo: NsdServiceInfo, errorCode: Int) {
                            main.post { if (request == generation) sink?.error("NSD_FAILED", "LAN advertisement could not be withdrawn.", null) }
                        }
                    }
                    registration = listener
                    try { nsd.registerService(info, NsdManager.PROTOCOL_DNS_SD, listener) }
                    catch (e: Exception) { registration = null; result.error("NSD_FAILED", "Service registration failed.", null) }
                }
                "withdraw" -> { stopAdvertising(); result.success(null) }
                else -> result.notImplemented()
            }
        }
        events.setStreamHandler(object : EventChannel.StreamHandler {
            override fun onListen(arguments: Any?, eventSink: EventChannel.EventSink) {
                sink = eventSink
                val listener = object : ConnectivityManager.NetworkCallback() {
                    private fun changed() { main.post { sink?.success(wifiNetwork()) } }
                    override fun onAvailable(network: Network) = changed()
                    override fun onLost(network: Network) = changed()
                    override fun onLinkPropertiesChanged(network: Network, linkProperties: android.net.LinkProperties) = changed()
                    override fun onCapabilitiesChanged(network: Network, networkCapabilities: NetworkCapabilities) = changed()
                }
                callback = listener
                connectivity.registerDefaultNetworkCallback(listener)
                sink?.success(wifiNetwork())
            }
            override fun onCancel(arguments: Any?) { stopWatching() }
        })
    }

    private fun stopWatching() {
        sink = null
        callback?.let { try { connectivity.unregisterNetworkCallback(it) } catch (_: Exception) {} }
        callback = null
    }
    private fun stopAdvertising() {
        generation++
        registration?.let { try { nsd.unregisterService(it) } catch (_: Exception) {} }
        registration = null
    }
    fun dispose() { stopAdvertising(); stopWatching(); methods.setMethodCallHandler(null); events.setStreamHandler(null) }
}
