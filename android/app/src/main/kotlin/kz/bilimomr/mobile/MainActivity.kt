package kz.bilimomr.mobile

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Matrix
import android.media.ExifInterface
import android.graphics.Color
import android.graphics.pdf.PdfRenderer
import android.os.ParcelFileDescriptor
import java.io.ByteArrayOutputStream
import java.io.File
import com.google.zxing.BinaryBitmap
import com.google.zxing.DecodeHintType
import com.google.zxing.common.GlobalHistogramBinarizer
import com.google.zxing.PlanarYUVLuminanceSource
import com.google.zxing.ReaderException
import com.google.zxing.common.HybridBinarizer
import com.google.zxing.qrcode.QRCodeReader
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMethodCodec

class MainActivity : FlutterActivity() {
    private external fun scan(
        luma: ByteArray, width: Int, height: Int, stride: Int, rotation: Int,
        geometry: FloatArray, rows: Int, options: Int, mode: Int,
        upsideDown: Boolean, qr: ByteArray, previewOnly: Boolean, reference: ByteArray?,
        diagnostics: Array<ByteArray?>?
    ): FloatArray?

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val messenger = flutterEngine.dartExecutor.binaryMessenger
        val queue = messenger.makeBackgroundTaskQueue()
        val channel = MethodChannel(messenger, "kz.bilimomr.mobile/omr", StandardMethodCodec.INSTANCE, queue)
        channel.setMethodCallHandler { call, result ->
            if (call.method == "renderPdf") {
                try {
                    result.success(renderPdf(requireNotNull(call.argument<String>("path"))))
                } catch (exception: Exception) {
                    result.error("pdf", exception.message, null)
                }
                return@setMethodCallHandler
            }
            if (call.method == "findBubbles" || call.method == "cropPage") {
                try {
                    System.loadLibrary("bilim_omr")
                    val rgba = requireNotNull(call.argument<ByteArray>("rgba"))
                    val width = requireNotNull(call.argument<Int>("width"))
                    val height = requireNotNull(call.argument<Int>("height"))
                    result.success(if (call.method == "cropPage") cropPage(rgba, width, height)
                        else findBubbles(rgba, width, height))
                } catch (exception: Exception) {
                    result.error("detector", exception.message, null)
                } catch (exception: LinkageError) {
                    result.error("engine_link", exception.message, null)
                }
                return@setMethodCallHandler
            }
            if (call.method != "analyze" && call.method != "analyzePhoto") {
                result.notImplemented()
                return@setMethodCallHandler
            }
            try {
                System.loadLibrary("bilim_omr")
                val isPhoto = call.method == "analyzePhoto"
                val rotation = requireNotNull(call.argument<Int>("rotation"))
                val path = call.argument<String>("path")
                val photo = if (isPhoto) loadPhoto(requireNotNull(path), rotation) else null
                val image = photo?.bytes ?: requireNotNull(call.argument<ByteArray>("luma"))
                val width = photo?.width ?: requireNotNull(call.argument<Int>("width"))
                val height = photo?.height ?: requireNotNull(call.argument<Int>("height"))
                val stride = photo?.width ?: requireNotNull(call.argument<Int>("stride"))
                val geometry = requireNotNull(call.argument<FloatArray>("geometry"))
                val rows = requireNotNull(call.argument<Int>("rows"))
                val options = requireNotNull(call.argument<Int>("options"))
                val mode = requireNotNull(call.argument<Int>("mode"))
                val hasQr = call.argument<Boolean>("hasQr") == true
                val tryFlipped = isPhoto && call.argument<Boolean>("tryFlipped") == true
                val debug = isPhoto && call.argument<Boolean>("debug") == true
                val reference = call.argument<ByteArray>("reference")
                val qr = ByteArray(384 * 384)
                var images = if (debug) arrayOfNulls<ByteArray>(3) else null
                var data = checkNotNull(scan(image, width, height, stride, if (isPhoto) 0 else rotation,
                    geometry, rows, options, mode, tryFlipped, qr, !isPhoto, reference, images))
                var token: String? = if (isPhoto && hasQr) decodeRoi(qr) else null
                var flipped = tryFlipped
                if (photo != null && hasQr && token == null) {
                    qr.fill(0)
                    val otherImages = if (debug) arrayOfNulls<ByteArray>(3) else null
                    val alternate = checkNotNull(scan(image, width, height, stride, 0, geometry,
                        rows, options, mode, !tryFlipped, qr, false, reference, otherImages))
                    val decoded = decodeRoi(qr)
                    if (decoded != null) {
                        token = decoded
                        flipped = !tryFlipped
                        data = alternate
                        images = otherImages
                    } else {
                        // A full-frame read can recover a QR outside the predicted ROI.
                        // Use its location to choose the orientation instead of assuming
                        // the first homography is upright.
                        val full = decodeFullWithLocation(photo)
                        if (full != null) {
                            val expectedTop = geometry[12] < geometry[1] * .5f
                            val inverted = (full.second < (data[4] + data[6] + data[8] + data[10]) * height / 4) != expectedTop
                            token = full.first
                            if (inverted != tryFlipped) {
                                flipped = inverted
                                data = alternate
                                images = otherImages
                            }
                        }
                    }
                }
                result.success(mapOf("data" to data, "qr" to token, "flipped" to flipped,
                    "corrected" to images?.get(0), "roi" to images?.get(1), "upright" to images?.get(2)))
            } catch (exception: Exception) {
                result.error("engine", exception.message, null)
            } catch (exception: LinkageError) {
                result.error("engine_link", exception.message, null)
            }
        }
    }

    private external fun cropPage(rgba: ByteArray, width: Int, height: Int): ByteArray?

    private external fun findBubbles(rgba: ByteArray, width: Int, height: Int): FloatArray?

    private fun renderPdf(path: String): ByteArray {
        val file = File(path)
        require(file.isFile && file.length() in 1..40_000_000)
        val descriptor = ParcelFileDescriptor.open(file, ParcelFileDescriptor.MODE_READ_ONLY)
        val renderer = try {
            PdfRenderer(descriptor)
        } catch (exception: Exception) {
            descriptor.close()
            throw exception
        }
        renderer.use { document ->
            require(document.pageCount > 0)
            document.openPage(0).use { page ->
                val scale = 1600.0 / maxOf(page.width, page.height)
                val bitmap = Bitmap.createBitmap(maxOf(1, (page.width * scale).toInt()),
                    maxOf(1, (page.height * scale).toInt()), Bitmap.Config.ARGB_8888)
                try {
                    bitmap.eraseColor(Color.WHITE)
                    page.render(bitmap, null, null, PdfRenderer.Page.RENDER_MODE_FOR_DISPLAY)
                    return ByteArrayOutputStream().use { stream ->
                        check(bitmap.compress(Bitmap.CompressFormat.PNG, 100, stream))
                        stream.toByteArray()
                    }
                } finally {
                    bitmap.recycle()
                }
            }
        }
    }

    private data class GrayFrame(val bytes: ByteArray, val width: Int, val height: Int)

    private fun loadPhoto(path: String, sensorRotation: Int): GrayFrame {
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeFile(path, bounds)
        require(bounds.outWidth > 0 && bounds.outHeight > 0) { "JPEG суреті ашылмады." }
        var sample = 1
        while (maxOf(bounds.outWidth, bounds.outHeight) / sample > 8192 ||
            (bounds.outWidth.toLong() * bounds.outHeight) / (sample * sample) > 25_000_000) {
            sample *= 2
        }
        val bitmap = checkNotNull(BitmapFactory.decodeFile(path, BitmapFactory.Options().apply {
            inSampleSize = sample
            inPreferredConfig = Bitmap.Config.ARGB_8888
        }))
        val rotation = try {
            when (ExifInterface(path).getAttributeInt(ExifInterface.TAG_ORIENTATION, ExifInterface.ORIENTATION_UNDEFINED)) {
                ExifInterface.ORIENTATION_ROTATE_90 -> 90
                ExifInterface.ORIENTATION_ROTATE_180 -> 180
                ExifInterface.ORIENTATION_ROTATE_270 -> 270
                ExifInterface.ORIENTATION_NORMAL -> 0
                else -> if (bitmap.width > bitmap.height) sensorRotation else 0
            }
        } catch (_: java.io.IOException) {
            if (bitmap.width > bitmap.height) sensorRotation else 0
        }
        val upright = if (rotation == 0) bitmap else Bitmap.createBitmap(bitmap, 0, 0,
            bitmap.width, bitmap.height, Matrix().apply { postRotate(rotation.toFloat()) }, true)
        if (upright !== bitmap) bitmap.recycle()
        try {
            val w = upright.width
            val h = upright.height
            val bytes = ByteArray(w * h)
            val pixels = IntArray(w)
            for (y in 0 until h) {
                upright.getPixels(pixels, 0, w, 0, y, w, 1)
                for (x in 0 until w) {
                    val pixel = pixels[x]
                    bytes[y*w+x] = ((77*Color.red(pixel) + 150*Color.green(pixel) +
                        29*Color.blue(pixel) + 128) shr 8).toByte()
                }
            }
            return GrayFrame(bytes, w, h)
        } finally {
            upright.recycle()
        }
    }

    private fun decode(bytes: ByteArray, width: Int, height: Int): String? {
        val source = PlanarYUVLuminanceSource(bytes, width, height, 0, 0, width, height, false)
        val hints = mapOf(DecodeHintType.TRY_HARDER to true)
        for (candidate in listOf(HybridBinarizer(source), GlobalHistogramBinarizer(source))) {
            try {
                return QRCodeReader().decode(BinaryBitmap(candidate), hints).text
            } catch (_: ReaderException) {
                // Both local adaptive and global thresholding can be needed on phone images.
            }
        }
        return null
    }

    private fun scaleGray(bytes: ByteArray, w: Int, h: Int, toW: Int, toH: Int): ByteArray {
        val result = ByteArray(toW * toH)
        for (y in 0 until toH) {
            val row = (y*h/toH)*w
            for (x in 0 until toW) result[y*toW+x] = bytes[row + x*w/toW]
        }
        return result
    }

    private fun decodeRoi(qr: ByteArray): String? =
        decode(qr, 384, 384) ?: decode(scaleGray(qr, 384, 384, 768, 768), 768, 768)
            ?: decode(scaleGray(qr, 384, 384, 192, 192), 192, 192)

    private fun decodeFullWithLocation(frame: GrayFrame): Pair<String, Float>? {
        for (scale in listOf(1, 2)) {
            val w = frame.width / scale
            val h = frame.height / scale
            val pixels = if (scale == 1) frame.bytes else scaleGray(frame.bytes, frame.width, frame.height, w, h)
            val source = PlanarYUVLuminanceSource(pixels, w, h, 0, 0, w, h, false)
            try {
                val result = QRCodeReader().decode(BinaryBitmap(HybridBinarizer(source)),
                    mapOf(DecodeHintType.TRY_HARDER to true))
                val points = result.resultPoints.filterNotNull()
                if (points.isNotEmpty()) return result.text to points.map { it.y }.average().toFloat() * scale
            } catch (_: ReaderException) {
                // Continue at the second scale.
            }
        }
        return null
    }
}
