package com.example.kiwi_companion

import com.m5stack.stackchan.bluetooth.NativeBluetoothBridge
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine

class MainActivity : FlutterActivity() {
    private var bluetoothBridge: NativeBluetoothBridge? = null
    private var lanBridge: KiwiLanBridge? = null
    private var pocketBridge: KiwiPocketTtsBridge? = null
    private var verifyBridge: KiwiModelVerifyBridge? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        bluetoothBridge = NativeBluetoothBridge(this, flutterEngine.dartExecutor.binaryMessenger).also { it.setup() }
        lanBridge = KiwiLanBridge(this, flutterEngine.dartExecutor.binaryMessenger).also { it.setup() }
        pocketBridge = KiwiPocketTtsBridge(flutterEngine.dartExecutor.binaryMessenger).also { it.setup() }
        verifyBridge = KiwiModelVerifyBridge(flutterEngine.dartExecutor.binaryMessenger).also { it.setup() }
    }

    override fun onDestroy() {
        bluetoothBridge?.dispose()
        bluetoothBridge = null
        lanBridge?.dispose()
        lanBridge = null
        pocketBridge?.dispose()
        pocketBridge = null
        verifyBridge?.dispose()
        verifyBridge = null
        super.onDestroy()
    }
}
