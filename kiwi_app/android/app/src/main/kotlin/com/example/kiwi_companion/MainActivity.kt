package com.example.kiwi_companion

import com.m5stack.stackchan.bluetooth.NativeBluetoothBridge
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine

class MainActivity : FlutterActivity() {
    private var bluetoothBridge: NativeBluetoothBridge? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        bluetoothBridge = NativeBluetoothBridge(this, flutterEngine.dartExecutor.binaryMessenger).also { it.setup() }
    }

    override fun onDestroy() {
        bluetoothBridge?.dispose()
        bluetoothBridge = null
        super.onDestroy()
    }
}
