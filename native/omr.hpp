#pragma once
#include <opencv2/core.hpp>
#include <array>
#include <vector>

namespace bilim {
enum class Mode { native, alternative, hybrid };
enum class Quality { ready, dark, blur, corners, far, near, shadow, glare, templateMismatch };
struct Bubble { cv::Rect2f box; };
struct Layout {
    cv::Size page;
    std::array<cv::Point2f, 4> anchors;
    cv::Rect2f qr{};
    std::vector<std::vector<Bubble>> rows;
    bool dayOne;
    cv::Mat registrationReference;
};
struct Answer {
    int code; // -4 corrected, -3 multiple, -2 uncertain, -1 blank, 0–4 selected
    std::vector<float> strengths;
    std::vector<cv::Point2f> overlay;
    std::vector<cv::Point2f> rectifiedCenters;
    float confidence = 0;
    float registration = 0;
};
struct Scan {
    Quality quality = Quality::corners;
    std::array<cv::Point2f, 4> pageCorners{};
    std::vector<Answer> answers;
    cv::Mat qr;
    cv::Mat rectified;
    std::array<cv::Point2f, 4> markerCenters{};
};
Scan analyze(const cv::Mat& gray, const Layout& layout, Mode mode, bool upsideDown, bool previewOnly = false, bool diagnostics = false);
}
