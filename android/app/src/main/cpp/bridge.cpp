#include <jni.h>
#include <opencv2/imgproc.hpp>
#if CV_VERSION_MAJOR >= 5
#include <opencv2/geometry/2d.hpp>
#endif
#include <opencv2/imgcodecs.hpp>
#include <algorithm>
#include "omr.hpp"

extern "C" JNIEXPORT jfloatArray JNICALL
Java_kz_bilimomr_mobile_MainActivity_scan(
    JNIEnv* env, jobject, jbyteArray luma, jint width, jint height, jint stride,
    jint rotation, jfloatArray geometry, jint rows, jint options, jint mode,
    jboolean upsideDown, jbyteArray qr, jboolean previewOnly, jbyteArray reference,
    jobjectArray diagnostics) {
    std::vector<float> result;
    try {
        const int length = env->GetArrayLength(luma);
        if (width < 32 || height < 32 || width > 8192 || height > 8192 || stride < width ||
            (height - 1LL) * stride + width > length || rows < 1 || rows > 120 ||
            (options != 4 && options != 5) || mode < 0 || mode > 2 ||
            env->GetArrayLength(geometry) != 15 + rows * options * 4 ||
            env->GetArrayLength(qr) != 384 * 384) return nullptr;
        cv::Mat compact(height, width, CV_8UC1);
        if (stride == width) {
            env->GetByteArrayRegion(luma, 0, width * height, reinterpret_cast<jbyte*>(compact.data));
        } else {
            for (int y = 0; y < height; ++y) {
                env->GetByteArrayRegion(luma, y * stride, width, reinterpret_cast<jbyte*>(compact.ptr(y)));
            }
        }
        if (rotation == 90) cv::rotate(compact, compact, cv::ROTATE_90_CLOCKWISE);
        else if (rotation == 180) cv::rotate(compact, compact, cv::ROTATE_180);
        else if (rotation == 270) cv::rotate(compact, compact, cv::ROTATE_90_COUNTERCLOCKWISE);
        std::vector<float> values(env->GetArrayLength(geometry));
        env->GetFloatArrayRegion(geometry, 0, values.size(), values.data());
        const auto* cursor = values.data();
        bilim::Layout layout;
        layout.page = {int(cursor[0]), int(cursor[1])};
        layout.dayOne = cursor[2] != 0;
        cursor += 3;
        for (auto& anchor : layout.anchors) {
            anchor = {cursor[0], cursor[1]};
            cursor += 2;
        }
        layout.qr = {cursor[0], cursor[1], cursor[2], cursor[3]};
        cursor += 4;
        for (int i = 0; i < rows; ++i) {
            std::vector<bilim::Bubble> row;
            for (int j = 0; j < options; ++j) {
                row.push_back({{cursor[0], cursor[1], cursor[2], cursor[3]}});
                cursor += 4;
            }
            layout.rows.push_back(std::move(row));
        }
        if (reference != nullptr && !previewOnly) {
            const int count = env->GetArrayLength(reference);
            std::vector<unsigned char> encoded(count);
            env->GetByteArrayRegion(reference, 0, count, reinterpret_cast<jbyte*>(encoded.data()));
            layout.registrationReference = cv::imdecode(encoded, cv::IMREAD_GRAYSCALE);
        }
        const auto output = bilim::analyze(compact, layout, static_cast<bilim::Mode>(mode),
                                          upsideDown, previewOnly, diagnostics != nullptr);
        result = {float(output.quality), float(compact.cols), float(compact.rows)};
        for (const auto& point : output.pageCorners) {
            result.insert(result.end(), {point.x, point.y});
        }
        for (const auto& point : output.markerCenters) {
            result.insert(result.end(), {point.x, point.y});
        }
        for (const auto& answer : output.answers) {
            result.insert(result.end(), {float(answer.code), answer.confidence, answer.registration});
            for (size_t j = 0; j < answer.strengths.size(); ++j) {
                const auto point = answer.overlay[j];
                const auto paper = answer.rectifiedCenters.empty() ? cv::Point2f() : answer.rectifiedCenters[j];
                result.insert(result.end(), {answer.strengths[j], point.x, point.y, paper.x/3, paper.y/3});
            }
        }
        if (!output.qr.empty()) {
            env->SetByteArrayRegion(qr, 0, 384 * 384, reinterpret_cast<const jbyte*>(output.qr.data));
        }
        if (diagnostics != nullptr) {
            const cv::Mat upright;
            const double scale = std::min(1., 1400. / std::max(compact.cols, compact.rows));
            cv::resize(compact, upright, {}, scale, scale, cv::INTER_AREA);
            const std::array<cv::Mat, 3> images{output.rectified, output.qr, upright};
            for (size_t i = 0; i < images.size(); ++i) {
                if (images[i].empty()) continue;
                std::vector<unsigned char> encoded;
                cv::imencode(".png", images[i], encoded);
                jbyteArray bytes = env->NewByteArray(encoded.size());
                if (bytes != nullptr) {
                    env->SetByteArrayRegion(bytes, 0, encoded.size(), reinterpret_cast<const jbyte*>(encoded.data()));
                    env->SetObjectArrayElement(diagnostics, i, bytes);
                    env->DeleteLocalRef(bytes);
                }
            }
        }
    } catch (const std::exception&) {
        return nullptr;
    }
    const auto array = env->NewFloatArray(result.size());
    if (array != nullptr) env->SetFloatArrayRegion(array, 0, result.size(), result.data());
    return array;
}

extern "C" JNIEXPORT jfloatArray JNICALL
Java_kz_bilimomr_mobile_MainActivity_findBubbles(
    JNIEnv* env, jobject, jbyteArray pixels, jint width, jint height) {
    if (width < 32 || height < 32 || width > 2000 || height > 2000 ||
        env->GetArrayLength(pixels) != 4LL * width * height) return nullptr;
    try {
        cv::Mat rgba(height, width, CV_8UC4), gray, binary;
        env->GetByteArrayRegion(pixels, 0, 4 * width * height, reinterpret_cast<jbyte*>(rgba.data));
        cv::cvtColor(rgba, gray, cv::COLOR_RGBA2GRAY);
        cv::adaptiveThreshold(gray, binary, 255, cv::ADAPTIVE_THRESH_GAUSSIAN_C, cv::THRESH_BINARY_INV, 39, 10);
        std::vector<std::vector<cv::Point>> contours;
        cv::findContours(binary, contours, cv::RETR_LIST, cv::CHAIN_APPROX_SIMPLE);
        std::vector<cv::Rect> boxes;
        const double scale = width / 595.;
        for (const auto& contour : contours) {
            if (contour.size() < 8) continue;
            const auto box = cv::boundingRect(contour);
            const double ratio = double(box.width) / box.height;
            const double coverage = cv::contourArea(contour) / box.area();
            if (box.width < 6 * scale || box.width > 22 * scale ||
                box.height < 3 * scale || box.height > 18 * scale ||
                ratio < .85 || ratio > 2.9 || coverage < .52 || coverage > .92) continue;
            bool duplicate = false;
            for (auto& existing : boxes) {
                if ((existing & box).area() > .55 * std::min(existing.area(), box.area())) {
                    if (box.area() > existing.area()) existing = box;
                    duplicate = true;
                    break;
                }
            }
            if (!duplicate) boxes.push_back(box);
            if (boxes.size() >= 850) break;
        }
        std::vector<float> data;
        for (const auto& box : boxes) {
            data.insert(data.end(), {float(box.x) / width, float(box.y) / height,
                float(box.br().x) / width, float(box.br().y) / height});
        }
        const auto array = env->NewFloatArray(data.size());
        if (array != nullptr && !data.empty()) env->SetFloatArrayRegion(array, 0, data.size(), data.data());
        return array;
    } catch (const std::exception&) {
        return nullptr;
    }
}

extern "C" JNIEXPORT jbyteArray JNICALL
Java_kz_bilimomr_mobile_MainActivity_cropPage(
    JNIEnv* env, jobject, jbyteArray pixels, jint width, jint height) {
    if (width < 32 || height < 32 || width > 2000 || height > 2000 ||
        env->GetArrayLength(pixels) != 4LL * width * height) return nullptr;
    try {
        cv::Mat rgba(height, width, CV_8UC4), gray, edges;
        env->GetByteArrayRegion(pixels, 0, 4 * width * height, reinterpret_cast<jbyte*>(rgba.data));
        cv::cvtColor(rgba, gray, cv::COLOR_RGBA2GRAY);
        cv::GaussianBlur(gray, gray, {5, 5}, 0);
        cv::Canny(gray, edges, 40, 120);
        cv::morphologyEx(edges, edges, cv::MORPH_CLOSE, cv::Mat::ones(5, 5, CV_8U));
        std::vector<std::vector<cv::Point>> contours;
        cv::findContours(edges, contours, cv::RETR_EXTERNAL, cv::CHAIN_APPROX_SIMPLE);
        std::vector<cv::Point> page;
        double best = width * height * .26;
        for (const auto& contour : contours) {
            std::vector<cv::Point> polygon;
            cv::approxPolyDP(contour, polygon, .025 * cv::arcLength(contour, true), true);
            if (polygon.size() != 4 || !cv::isContourConvex(polygon)) continue;
            const double size = cv::contourArea(polygon);
            if (size <= best) continue;
            page = polygon;
            best = size;
        }
        if (page.empty()) return nullptr;
        std::sort(page.begin(), page.end(), [](auto a, auto b) { return a.y < b.y; });
        if (page[0].x > page[1].x) std::swap(page[0], page[1]);
        if (page[2].x > page[3].x) std::swap(page[2], page[3]);
        const std::array<cv::Point2f, 4> source{page[0], page[1], page[2], page[3]};
        const float w = std::max(cv::norm(source[0] - source[1]), cv::norm(source[2] - source[3]));
        const float h = std::max(cv::norm(source[0] - source[2]), cv::norm(source[1] - source[3]));
        if (w < 100 || h < 100 || w / h > 1.2 || w / h < .4) return nullptr;
        const std::array<cv::Point2f, 4> target{{{0, 0}, {w - 1, 0}, {0, h - 1}, {w - 1, h - 1}}};
        cv::Mat cropped, bgr;
        cv::warpPerspective(rgba, cropped, cv::getPerspectiveTransform(source.data(), target.data()),
                            {cvRound(w), cvRound(h)});
        cv::cvtColor(cropped, bgr, cv::COLOR_RGBA2BGR);
        std::vector<unsigned char> encoded;
        if (!cv::imencode(".png", bgr, encoded)) return nullptr;
        const auto array = env->NewByteArray(encoded.size());
        if (array != nullptr) env->SetByteArrayRegion(array, 0, encoded.size(),
            reinterpret_cast<const jbyte*>(encoded.data()));
        return array;
    } catch (const std::exception&) {
        return nullptr;
    }
}
