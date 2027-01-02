package io.teamrelay.phone

import androidx.camera.core.CameraSelector
import androidx.camera.core.ImageAnalysis
import androidx.camera.core.Preview
import androidx.camera.lifecycle.ProcessCameraProvider
import androidx.camera.view.PreviewView
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.viewinterop.AndroidView
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.google.zxing.BarcodeFormat
import com.google.zxing.BinaryBitmap
import com.google.zxing.DecodeHintType
import com.google.zxing.PlanarYUVLuminanceSource
import com.google.zxing.common.HybridBinarizer
import com.google.zxing.qrcode.QRCodeReader
import java.util.concurrent.Executors

// Finds a code in the camera's picture, on this phone. Nothing is kept.
@Composable
fun Scanner(modifier: Modifier, found: (String) -> Unit, broken: () -> Unit) {
    val context = LocalContext.current; val owner = LocalLifecycleOwner.current
    val view = remember { PreviewView(context).apply { implementationMode = PreviewView.ImplementationMode.COMPATIBLE } } // Can have round corners.
    DisposableEffect(owner) {
        val thread = Executors.newSingleThreadExecutor(); val coming = ProcessCameraProvider.getInstance(context); var over = false
        coming.addListener({
            if (!over) runCatching {
                val preview = Preview.Builder().build().apply { surfaceProvider = view.surfaceProvider }
                val frames = ImageAnalysis.Builder().setBackpressureStrategy(ImageAnalysis.STRATEGY_KEEP_ONLY_LATEST).build()
                frames.setAnalyzer(thread) { image -> image.use { read(it)?.let { text -> view.post { if (!over) { over = true; found(text) } } } } }
                coming.get().bindToLifecycle(owner, CameraSelector.DEFAULT_BACK_CAMERA, preview, frames)
            }.onFailure { broken() }
        }, context.mainExecutor)
        onDispose { over = true; runCatching { coming.get().unbindAll() }; thread.shutdown() }
    }
    AndroidView({ view }, modifier)
}

private fun read(image: androidx.camera.core.ImageProxy): String? {
    val plane = image.planes[0]; val bytes = ByteArray(plane.buffer.remaining()).also { plane.buffer.get(it) }
    val source = PlanarYUVLuminanceSource(bytes, plane.rowStride, bytes.size / plane.rowStride, 0, 0, image.width.coerceAtMost(plane.rowStride), image.height.coerceAtMost(bytes.size / plane.rowStride), false)
    return runCatching { QRCodeReader().decode(BinaryBitmap(HybridBinarizer(source)), mapOf(DecodeHintType.TRY_HARDER to true, DecodeHintType.POSSIBLE_FORMATS to listOf(BarcodeFormat.QR_CODE))).text }.getOrNull()
}
