#import "BilimOmrPlugin.h"
#import <CoreGraphics/CoreGraphics.h>
#import <ImageIO/ImageIO.h>
#import <Vision/Vision.h>

#include <algorithm>
#include <cmath>
#include <cstring>
#include <opencv2/imgcodecs.hpp>
#include <opencv2/imgproc.hpp>
#include "../omr.hpp"

namespace {
constexpr int qrSide = 384;

// SheetTemplate.geometry sends 3 pixels per PDF point, for source pages up to 2000 points.
constexpr int maxRectifiedPagePixels = 2000 * 3;

NSData *typedData(id value, FlutterStandardDataType type) {
    if (![value isKindOfClass:FlutterStandardTypedData.class]) return nil;
    FlutterStandardTypedData *typed = value;
    return typed.type == type ? typed.data : nil;
}

cv::Mat rotateFrame(cv::Mat gray, int rotation) {
    if (rotation == 90) cv::rotate(gray, gray, cv::ROTATE_90_CLOCKWISE);
    else if (rotation == 180) cv::rotate(gray, gray, cv::ROTATE_180);
    else if (rotation == 270) cv::rotate(gray, gray, cv::ROTATE_90_COUNTERCLOCKWISE);
    return gray;
}

cv::Mat readPreview(NSDictionary *args) {
    NSData *bytes = typedData(args[@"luma"], FlutterStandardDataTypeUInt8);
    const int width = [args[@"width"] intValue];
    const int height = [args[@"height"] intValue];
    const int stride = [args[@"stride"] intValue];
    if (!bytes || width < 32 || height < 32 || width > 8192 || height > 8192 ||
        stride < width || (height - 1LL) * stride + width > bytes.length) return {};
    const cv::Mat padded(height, width, CV_8UC1, const_cast<void *>(bytes.bytes), stride);
    return rotateFrame(padded.clone(), [args[@"rotation"] intValue]);
}

cv::Mat readPhoto(NSString *path, int sensorRotation) {
    NSURL *url = [NSURL fileURLWithPath:path];
    CGImageSourceRef source = CGImageSourceCreateWithURL((__bridge CFURLRef)url, nullptr);
    if (!source) return {};
    NSDictionary *metadata = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(source, 0, nullptr));
    const double width = [metadata[(__bridge NSString *)kCGImagePropertyPixelWidth] doubleValue];
    const double height = [metadata[(__bridge NSString *)kCGImagePropertyPixelHeight] doubleValue];
    if (width < 32 || height < 32) {
        CFRelease(source);
        return {};
    }
    const double scale = std::min(1.0, std::sqrt(25'000'000.0 / (width * height)));
    NSDictionary *options = @{
        (__bridge NSString *)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
        (__bridge NSString *)kCGImageSourceCreateThumbnailWithTransform: @YES,
        (__bridge NSString *)kCGImageSourceThumbnailMaxPixelSize: @(std::min(8192.0, std::ceil(std::max(width, height) * scale))),
    };
    CGImageRef image = CGImageSourceCreateThumbnailAtIndex(source, 0, (__bridge CFDictionaryRef)options);
    CFRelease(source);
    if (!image) return {};

    cv::Mat gray(static_cast<int>(CGImageGetHeight(image)),
                 static_cast<int>(CGImageGetWidth(image)), CV_8UC1);
    CGColorSpaceRef space = CGColorSpaceCreateDeviceGray();
    CGContextRef context = CGBitmapContextCreate(gray.data, gray.cols, gray.rows, 8,
                                                  gray.step[0], space, kCGImageAlphaNone);
    CGColorSpaceRelease(space);
    if (context) {
        CGContextDrawImage(context, CGRectMake(0, 0, gray.cols, gray.rows), image);
        CGContextRelease(context);
    } else {
        gray.release();
    }
    CGImageRelease(image);
    if (!metadata[(__bridge NSString *)kCGImagePropertyOrientation] && gray.cols > gray.rows) {
        return rotateFrame(std::move(gray), sensorRotation);
    }
    return gray;
}

bool readLayout(NSDictionary *args, int rows, int options, bilim::Layout &layout) {
    NSData *packed = typedData(args[@"geometry"], FlutterStandardDataTypeFloat32);
    const size_t count = 15 + rows * options * 4;
    if (!packed || packed.length != count * sizeof(float)) return false;
    std::vector<float> values(count);
    std::memcpy(values.data(), packed.bytes, packed.length);
    if (values[0] < 32 || values[1] < 32 ||
        values[0] > maxRectifiedPagePixels || values[1] > maxRectifiedPagePixels ||
        !std::all_of(values.begin(), values.end(), [](float value) { return std::isfinite(value); })) {
        return false;
    }
    const float *cursor = values.data();
    layout.page = {int(cursor[0]), int(cursor[1])};
    layout.dayOne = cursor[2] != 0;
    cursor += 3;
    for (auto &anchor : layout.anchors) {
        anchor = {cursor[0], cursor[1]};
        cursor += 2;
    }
    layout.qr = {cursor[0], cursor[1], cursor[2], cursor[3]};
    cursor += 4;
    for (int i = 0; i < rows; ++i) {
        auto &row = layout.rows.emplace_back();
        for (int j = 0; j < options; ++j) {
            row.push_back({{cursor[0], cursor[1], cursor[2], cursor[3]}});
            cursor += 4;
        }
    }
    return true;
}

NSString *readQr(const cv::Mat &gray, double *centerY = nullptr) {
    if (gray.empty()) return nil;
    const cv::Mat pixels = gray.isContinuous() ? gray : gray.clone();
    NSData *bytes = [NSData dataWithBytes:pixels.data length:pixels.total()];
    CGDataProviderRef provider = CGDataProviderCreateWithCFData((__bridge CFDataRef)bytes);
    if (!provider) return nil;
    CGColorSpaceRef space = CGColorSpaceCreateDeviceGray();
    CGImageRef image = CGImageCreate(pixels.cols, pixels.rows, 8, 8, pixels.step[0],
        space, kCGImageAlphaNone, provider, nullptr, false, kCGRenderingIntentDefault);
    CGColorSpaceRelease(space);
    CGDataProviderRelease(provider);
    if (!image) return nil;
    VNImageRequestHandler *handler = [[VNImageRequestHandler alloc] initWithCGImage:image options:@{}];
    CGImageRelease(image);
    VNDetectBarcodesRequest *request = [VNDetectBarcodesRequest new];
    request.symbologies = @[VNBarcodeSymbologyQR];
    if (![handler performRequests:@[request] error:nullptr]) return nil;
    for (VNBarcodeObservation *observation in request.results) {
        NSString *payload = observation.payloadStringValue;
        if (payload.length == 0) continue;
        if (centerY) *centerY = 1.0 - CGRectGetMidY(observation.boundingBox);
        return payload;
    }
    return nil;
}

NSString *readQrRoi(const cv::Mat &roi) {
    NSString *token = readQr(roi);
    if (token || roi.empty()) return token;
    cv::Mat scaled, threshold;
    cv::adaptiveThreshold(roi, threshold, 255, cv::ADAPTIVE_THRESH_GAUSSIAN_C,
                          cv::THRESH_BINARY, 31, 7);
    token = readQr(threshold);
    if (token) return token;
    cv::resize(roi, scaled, cv::Size(qrSide * 2, qrSide * 2), 0, 0, cv::INTER_CUBIC);
    token = readQr(scaled);
    if (token) return token;
    cv::resize(roi, scaled, cv::Size(qrSide / 2, qrSide / 2), 0, 0, cv::INTER_AREA);
    return readQr(scaled);
}

void addPng(NSMutableDictionary *response, NSString *key, const cv::Mat &image) {
    if (image.empty()) return;
    std::vector<unsigned char> encoded;
    if (cv::imencode(".png", image, encoded)) {
        response[key] = [FlutterStandardTypedData typedDataWithBytes:
                         [NSData dataWithBytes:encoded.data() length:encoded.size()]];
    }
}

id analyze(NSDictionary *args, bool photo) {
    const int rows = [args[@"rows"] intValue];
    const int options = [args[@"options"] intValue];
    const int mode = [args[@"mode"] intValue];
    bilim::Layout layout;
    if (rows < 1 || rows > 120 || (options != 4 && options != 5) || mode < 0 || mode > 2 ||
        !readLayout(args, rows, options, layout)) {
        return [FlutterError errorWithCode:@"engine" message:@"Invalid scan template" details:nil];
    }

    NSString *path = args[@"path"];
    cv::Mat gray;
    if (photo) {
        if ([path isKindOfClass:NSString.class] && path.length > 0) {
            gray = readPhoto(path, [args[@"rotation"] intValue]);
        }
    } else {
        gray = readPreview(args);
    }
    if (gray.empty()) {
        return [FlutterError errorWithCode:@"engine" message:@"Camera frame could not be read" details:nil];
    }

    NSData *reference = typedData(args[@"reference"], FlutterStandardDataTypeUInt8);
    if (photo && reference.length > 0) {
        const auto *bytes = static_cast<const unsigned char *>(reference.bytes);
        layout.registrationReference = cv::imdecode(
            std::vector<unsigned char>(bytes, bytes + reference.length), cv::IMREAD_GRAYSCALE);
    }
    const bool debug = photo && [args[@"debug"] boolValue];
    const auto scan = [&](bool upsideDown) {
        return bilim::analyze(gray, layout, static_cast<bilim::Mode>(mode), upsideDown, !photo, debug);
    };
    bool flipped = photo && [args[@"tryFlipped"] boolValue];
    auto output = scan(flipped);
    NSString *token = nil;
    if (photo && [args[@"hasQr"] boolValue]) {
        token = readQrRoi(output.qr);
        if (!token) {
            auto alternate = scan(!flipped);
            token = readQrRoi(alternate.qr);
            bool useAlternate = token != nil;
            if (!token) {
                double centerY = 0;
                token = readQr(gray, &centerY);
                if (!token) {
                    cv::Mat half;
                    cv::resize(gray, half, {}, 0.5, 0.5, cv::INTER_AREA);
                    token = readQr(half, &centerY);
                }
                if (token) {
                    float pageMiddleY = 0;
                    for (const auto &point : output.pageCorners) pageMiddleY += point.y / 4;
                    const bool expectedTop = layout.qr.y < layout.page.height * .5;
                    const bool inverted = (centerY < pageMiddleY) != expectedTop;
                    useAlternate = inverted != flipped;
                }
            }
            if (useAlternate) {
                flipped = !flipped;
                output = std::move(alternate);
            }
        }
    }

    std::vector<float> data{float(output.quality), float(gray.cols), float(gray.rows)};
    for (const auto &point : output.pageCorners) data.insert(data.end(), {point.x, point.y});
    for (const auto &point : output.markerCenters) data.insert(data.end(), {point.x, point.y});
    for (const auto &answer : output.answers) {
        data.insert(data.end(), {float(answer.code), answer.confidence, answer.registration});
        for (size_t j = 0; j < answer.strengths.size(); ++j) {
            const auto point = answer.overlay[j];
            const auto paper = answer.rectifiedCenters.empty() ? cv::Point2f() : answer.rectifiedCenters[j];
            data.insert(data.end(), {answer.strengths[j], point.x, point.y, paper.x / 3, paper.y / 3});
        }
    }
    FlutterStandardTypedData *values = [FlutterStandardTypedData typedDataWithFloat32:
        [NSData dataWithBytes:data.data() length:data.size() * sizeof(float)]];
    NSMutableDictionary *response = [@{@"data": values, @"flipped": @(flipped)} mutableCopy];
    if (token) response[@"qr"] = token;
    if (debug) {
        cv::Mat upright;
        const double scale = std::min(1.0, 1400.0 / std::max(gray.cols, gray.rows));
        cv::resize(gray, upright, {}, scale, scale, cv::INTER_AREA);
        addPng(response, @"upright", upright);
        addPng(response, @"corrected", output.rectified);
        addPng(response, @"roi", output.qr);
    }
    return response;
}
} // namespace

@implementation BilimOmrPlugin

+ (void)registerWithRegistrar:(NSObject<FlutterPluginRegistrar> *)registrar {
    FlutterMethodChannel *channel = [FlutterMethodChannel methodChannelWithName:@"kz.bilimomr.mobile/omr"
                                                               binaryMessenger:registrar.messenger];
    dispatch_queue_t queue = dispatch_queue_create("kz.bilimomr.mobile.vision", DISPATCH_QUEUE_SERIAL);
    [channel setMethodCallHandler:^(FlutterMethodCall *call, FlutterResult result) {
        const bool photo = [call.method isEqualToString:@"analyzePhoto"];
        if (!photo && ![call.method isEqualToString:@"analyze"]) {
            result(FlutterMethodNotImplemented);
            return;
        }
        if (![call.arguments isKindOfClass:NSDictionary.class]) {
            result([FlutterError errorWithCode:@"engine" message:@"Missing frame parameters" details:nil]);
            return;
        }
        dispatch_async(queue, ^{
            @autoreleasepool {
                id response;
                try {
                    response = analyze(call.arguments, photo);
                } catch (const std::exception &) {
                    response = [FlutterError errorWithCode:@"engine" message:@"OMR analysis failed" details:nil];
                }
                dispatch_async(dispatch_get_main_queue(), ^{ result(response); });
            }
        });
    }];
}
@end
