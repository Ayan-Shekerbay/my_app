#include "omr.hpp"
#include <opencv2/imgproc.hpp>
#if CV_VERSION_MAJOR >= 5
#include <opencv2/geometry/2d.hpp>
#endif
#include <algorithm>
#include <cmath>
#include <limits>

namespace bilim {
namespace {
float percentile(std::vector<float> values, float fraction) {
    if (values.empty()) return 0;
    const auto index = static_cast<size_t>(fraction * (values.size() - 1));
    std::nth_element(values.begin(), values.begin() + index, values.end());
    return values[index];
}

cv::Rect clipped(const cv::Mat& image, cv::Rect2f box) {
    return cv::Rect(cvFloor(box.x), cvFloor(box.y), cvCeil(box.width), cvCeil(box.height)) &
        cv::Rect(0, 0, image.cols, image.rows);
}

std::vector<float> sample(const cv::Mat& image, const cv::Rect& region) {
    std::vector<float> values;
    for (int y = region.y; y < region.br().y; y += 2) {
        for (int x = region.x; x < region.br().x; x += 2) {
            values.push_back(image.at<unsigned char>(y, x));
        }
    }
    return values;
}

bool locate(const cv::Mat& gray, const cv::Mat& mask, std::vector<cv::Point2f>& points) {
    cv::Mat labels, stats, centers;
    cv::connectedComponentsWithStats(mask, labels, stats, centers);
    const float expected = std::min(gray.cols, gray.rows) * 17.7f / 595;
    for (const auto relative : {cv::Point2f(0, 0), {1, 0}, {0, 1}, {1, 1}}) {
        float best = std::numeric_limits<float>::infinity();
        cv::Point2f selected;
        for (int i = 1; i < stats.rows; ++i) {
            const int* box = stats.ptr<int>(i);
            const float w = box[2], h = box[3];
            if (box[0] <= 0 || box[1] <= 0 || box[0] + w >= gray.cols ||
                box[1] + h >= gray.rows || w < expected * .35 || h < expected * .35 ||
                w > expected * 2.2 || h > expected * 2.2 || w / h < .60 ||
                w / h > 1.65 || box[4] / (w * h) < .66) continue;
            const cv::Point2f center(centers.at<double>(i, 0), centers.at<double>(i, 1));
            const float dx = std::abs(center.x / gray.cols - relative.x);
            const float dy = std::abs(center.y / gray.rows - relative.y);
            const float cost = dx + dy + .075f * std::abs(w / expected - 1);
            if (dx < .32f && dy < .32f && cost < best) {
                selected = center;
                best = cost;
            }
        }
        if (!std::isfinite(best)) {
            points.clear();
            return false;
        }
        points.push_back(selected);
    }
    return true;
}

cv::Mat normalizePaper(const cv::Mat& page) {
    cv::Mat paper, light, normalized;
    cv::resize(page, paper, {}, .25, .25, cv::INTER_AREA);
    cv::morphologyEx(paper, paper, cv::MORPH_CLOSE, cv::getStructuringElement(cv::MORPH_RECT, {19, 19}));
    cv::GaussianBlur(paper, paper, {9, 9}, 0);
    cv::resize(paper, light, page.size());
    cv::max(light, 55, light);
    cv::divide(page, light, normalized, 245);
    return normalized;
}

struct Evidence {
    float fill;
    float breadth;
    float median;
    bool outline;
};

Evidence measure(const cv::Mat& page, const cv::Mat& binary, const cv::Rect2f& box, bool dayOne) {
    const cv::Point2f center = (box.tl() + box.br()) * .5f;
    const float rx = box.width * (dayOne ? .26f : .27f);
    const float ry = box.height * (dayOne ? .18f : .19f);
    const auto paper = sample(page, clipped(page, {center.x - 20, center.y - 8, 41, 21}));
    const float light = percentile(paper, .87f);
    const auto region = clipped(page, {center.x - rx, center.y - ry, rx * 2 + 1, ry * 2 + 1});
    std::vector<float> contrast;
    float marked = 0, darkness = 0;
    for (int y = region.y; y < region.br().y; ++y) {
        for (int x = region.x; x < region.br().x; ++x) {
            const float dx = (x - center.x) / rx, dy = (y - center.y) / ry;
            if (dx * dx + dy * dy <= 1) {
                const float difference = light - page.at<unsigned char>(y, x);
                const float ratio = std::clamp(difference / 85, 0.f, 1.f);
                marked += (binary.at<unsigned char>(y, x) && ratio >= .14f) || ratio >= .24f;
                darkness += ratio;
                contrast.push_back(difference);
            }
        }
    }
    if (contrast.empty()) return {};
    int darker = 0;
    for (int i = 0; i < 16; ++i) {
        const float angle = float(i * CV_PI / 8);
        const int x = cvRound(center.x + std::cos(angle) * box.width * .47f);
        const int y = cvRound(center.y + std::sin(angle) * box.height * .45f);
        if (x >= 0 && x < page.cols && y >= 0 && y < page.rows &&
            light - page.at<unsigned char>(y, x) >= 32) ++darker;
    }
    return {(.68f * marked + .32f * darkness) / contrast.size(),
        percentile(contrast, .25f), percentile(contrast, .50f), darker >= 2};
}

bool crossedOut(const cv::Mat& page, cv::Point2f center) {
    const auto box = clipped(page, {center.x - 16, center.y - 23, 33, 45});
    cv::Mat edges;
    cv::Canny(page(box), edges, 45, 120);
    std::vector<cv::Vec4i> lines;
    cv::HoughLinesP(edges, lines, 1, CV_PI / 180, 11, 18, 3);
    const float row = center.y - box.y, column = center.x - box.x;
    for (const auto& line : lines) {
        const int top = std::min(line[1], line[3]), bottom = std::max(line[1], line[3]);
        if (top < row && bottom >= row && (row - top >= 16 || bottom - row >= 11)) {
            const float intersection = line[0] + (line[2] - line[0]) * (row - line[1]) /
                (line[3] - line[1]);
            if (std::abs(intersection - column) <= 7) return true;
        }
    }
    return false;
}

int classify(const std::vector<Evidence>& cells, const std::vector<int>& ranks, bool dayOne) {
    const auto& first = cells[ranks[0]];
    const auto& second = cells[ranks[1]];
    const auto third = cells[ranks[cells.size() - 2]];
    if (dayOne) {
        if (second.breadth >= 24 && second.median >= 35 && second.breadth - third.breadth >= 15) return -3;
        if (first.breadth >= 36 && first.breadth - second.breadth >= 22 &&
            second.breadth < 20 && second.median < 32) return ranks[0];
        return first.fill < .14f && first.median <= 12 && first.breadth <= 8 ? -1 : -2;
    }
    const float runnerUp = second.fill - third.fill;
    if (second.fill >= .36f && (runnerUp >= .20f || second.fill >= .48f * first.fill)) return -3;
    if (first.fill >= .57f && second.fill < .39f && first.fill - second.fill >= .34f &&
        (runnerUp < .14f || (second.fill < .25f && runnerUp < .19f))) return ranks[0];
    return first.fill >= .14f ? -2 : -1;
}

float globalThreshold(std::vector<float> intensities) {
    std::sort(intensities.begin(), intensities.end());
    float gap = 12, threshold = 30;
    for (size_t i = 1; i < intensities.size(); ++i) {
        const float middle = (intensities[i] + intensities[i - 1]) * .5f;
        const float distance = intensities[i] - intensities[i - 1];
        if (middle >= 22 && middle <= 65 && distance > gap) {
            gap = distance;
            threshold = middle;
        }
    }
    return threshold;
}

Quality previewQuality(const cv::Mat& gray, const cv::Mat& toPage, const cv::Size layoutSize) {
    const cv::Size size(420, 594);
    cv::Mat transform = toPage.clone();
    transform.row(0) *= double(size.width) / layoutSize.width;
    transform.row(1) *= double(size.height) / layoutSize.height;
    cv::Mat preview;
    cv::warpPerspective(gray, preview, transform, size, cv::INTER_LINEAR, cv::BORDER_REPLICATE);

    // Use the lighter pixels in each tile to measure paper illumination
    // without treating printed characters or filled bubbles as shadows.
    constexpr int columns = 6, rows = 8;
    const cv::Rect content(24, 32, 372, 528);
    const int tileWidth = content.width / columns, tileHeight = content.height / rows;
    std::vector<float> paper;
    paper.reserve(columns * rows);
    for (int y = 0; y < rows; ++y) {
        for (int x = 0; x < columns; ++x) {
            const cv::Rect tile(content.x + x * tileWidth, content.y + y * tileHeight, tileWidth, tileHeight);
            paper.push_back(percentile(sample(preview, tile), .85f));
        }
    }
    const float bright = percentile(paper, .90f), dim = percentile(paper, .10f);
    if (bright < 125) return Quality::dark;
    if (bright - dim >= 40 && dim < bright * .84f) return Quality::shadow;

    cv::Mat laplacian;
    cv::Laplacian(preview(content), laplacian, CV_32F);
    cv::Scalar mean, deviation;
    cv::meanStdDev(laplacian, mean, deviation);
    return deviation[0] < 8 ? Quality::blur : Quality::ready;
}

int alternative(const std::vector<Evidence>& cells, float threshold) {
    int selected = -1;
    bool marginal = false;
    for (size_t i = 0; i < cells.size(); ++i) {
        if (cells[i].median >= threshold + 6) {
            if (selected >= 0) return -3;
            selected = static_cast<int>(i);
        } else if (cells[i].median >= threshold - 10 || cells[i].fill >= .14f) {
            marginal = true;
        }
    }
    return marginal ? -2 : selected;
}
}

Scan analyze(const cv::Mat& gray, const Layout& layout, Mode mode, bool upsideDown, bool previewOnly, bool diagnostics) {
    Scan output;
    cv::Mat reduced, mask;
    const double ratio = std::min(1., (previewOnly ? 720. : 1100.) / std::max(gray.cols, gray.rows));
    cv::resize(gray, reduced, {}, ratio, ratio, cv::INTER_AREA);
    const auto lights = sample(reduced, {0, 0, reduced.cols, reduced.rows});
    const float light = percentile(lights, .92f);
    if (light < 115) {
        output.quality = Quality::dark;
        return output;
    }

    cv::threshold(reduced, mask, std::clamp(light * .66f, 90.f, 170.f), 255, cv::THRESH_BINARY_INV);
    std::vector<cv::Point2f> points;
    if (!locate(reduced, mask, points)) {
        cv::adaptiveThreshold(reduced, mask, 255, cv::ADAPTIVE_THRESH_GAUSSIAN_C,
                              cv::THRESH_BINARY_INV, 51, 19);
        cv::morphologyEx(mask, mask, cv::MORPH_OPEN, cv::Mat::ones(3, 3, CV_8U));
        if (!locate(reduced, mask, points)) return output;
    }
    const std::vector<cv::Point2f> polygon{points[0], points[1], points[3], points[2]};
    if (!cv::isContourConvex(polygon)) return output;
    const float spread = cv::contourArea(polygon) / reduced.total();
    if (spread < .29f) {
        output.quality = Quality::far;
        return output;
    }
    const double top = cv::norm(points[0] - points[1]), bottom = cv::norm(points[2] - points[3]);
    const double left = cv::norm(points[0] - points[2]), right = cv::norm(points[1] - points[3]);
    if (std::min(top, bottom) < .62 * std::max(top, bottom) ||
        std::min(left, right) < .62 * std::max(left, right)) return output;
    if (upsideDown) std::reverse(points.begin(), points.end());
    for (size_t i = 0; i < points.size(); ++i) {
        auto& point = points[i];
        point.x = (point.x + .5f) / ratio - .5f;
        point.y = (point.y + .5f) / ratio - .5f;
        // Refine the coarse centroid on the original luma. Keep the component
        // that contains the original estimate rather than a neighboring glyph.
        const float radius = std::min(top, bottom) / ratio * .023f;
        const auto patch = clipped(gray, {point.x - radius, point.y - radius, 2*radius, 2*radius});
        if (patch.width >= 5 && patch.height >= 5) {
            cv::Mat ink, labels, stats, centers;
            cv::threshold(gray(patch), ink, 0, 255, cv::THRESH_BINARY_INV | cv::THRESH_OTSU);
            const int components = cv::connectedComponentsWithStats(ink, labels, stats, centers);
            const int x = std::clamp(cvRound(point.x) - patch.x, 0, patch.width - 1);
            const int y = std::clamp(cvRound(point.y) - patch.y, 0, patch.height - 1);
            const int label = labels.at<int>(y, x);
            if (components > 1 && label > 0) {
                const int* box = stats.ptr<int>(label);
                if (box[0] > 0 && box[1] > 0 && box[0] + box[2] < patch.width &&
                    box[1] + box[3] < patch.height && box[4] >= .2f * patch.area()) {
                    point = {float(centers.at<double>(label, 0)) + patch.x,
                             float(centers.at<double>(label, 1)) + patch.y};
                }
            }
        }
        output.markerCenters[i] = {point.x / gray.cols, point.y / gray.rows};
    }
    const cv::Mat toPage = cv::getPerspectiveTransform(points.data(), layout.anchors.data());
    const cv::Mat fromPage = toPage.inv();
    std::vector<cv::Point2f> border{{0, 0}, {float(layout.page.width), 0},
        {float(layout.page.width), float(layout.page.height)}, {0, float(layout.page.height)}};
    cv::perspectiveTransform(border, border, fromPage);
    if (previewOnly) {
        // The live guide is shared by both sections. A small frame margin
        // covers their slightly different fiducial-to-paper distances.
        const float margin = std::min(gray.cols, gray.rows) * .015f;
        if (std::any_of(border.begin(), border.end(), [&](const auto& point) {
            return !std::isfinite(point.x) || !std::isfinite(point.y) ||
                point.x < margin || point.y < margin ||
                point.x > gray.cols - 1 - margin || point.y > gray.rows - 1 - margin;
        })) {
            output.quality = Quality::near;
            return output;
        }
        for (size_t i = 0; i < border.size(); ++i) {
            output.pageCorners[i] = {border[i].x / gray.cols, border[i].y / gray.rows};
        }
        output.quality = previewQuality(gray, toPage, layout.page);
        return output;
    }
    cv::Rect2f required = layout.qr;
    for (const auto& row : layout.rows) {
        for (const auto& bubble : row) {
            required = required.empty() ? bubble.box : (required | bubble.box);
        }
    }
    const std::vector<cv::Point2f> requiredCorners{required.tl(), {required.br().x, required.tl().y},
        required.br(), {required.tl().x, required.br().y}};
    std::vector<cv::Point2f> visible;
    cv::perspectiveTransform(requiredCorners, visible, fromPage);
    if (std::any_of(visible.begin(), visible.end(), [&](auto point) {
        return point.x < 0 || point.y < 0 || point.x > gray.cols - 1 || point.y > gray.rows - 1;
    })) {
        output.quality = Quality::near;
        return output;
    }
    for (size_t i = 0; i < border.size(); ++i) {
        output.pageCorners[i] = {border[i].x / gray.cols, border[i].y / gray.rows};
    }
    cv::Mat rectified, laplacian, blurSample;
    cv::warpPerspective(gray, rectified, toPage, layout.page, cv::INTER_LINEAR, cv::BORDER_CONSTANT, 255);
    if (diagnostics) output.rectified = rectified;
    if (layout.qr.area() > 0) {
        const auto box = layout.qr;
        // Include the quiet zone and tolerate printer margins, without
        // stretching a non-square source rectangle into a square.
        const auto region = clipped(rectified, {box.x - 24, box.y - 24, box.width + 48, box.height + 48});
        if (!region.empty()) {
            const auto side = std::max(region.width, region.height);
            cv::Mat padded(side, side, CV_8UC1, cv::Scalar(255));
            rectified(region).copyTo(padded(cv::Rect((side-region.width)/2, (side-region.height)/2,
                                                    region.width, region.height)));
            cv::resize(padded, output.qr, {384, 384}, 0, 0, cv::INTER_LINEAR);
        }
    }
    cv::resize(rectified, blurSample, {420, 594}, 0, 0, cv::INTER_AREA);
    cv::Laplacian(blurSample, laplacian, CV_32F);
    cv::Scalar mean, deviation;
    cv::meanStdDev(laplacian, mean, deviation);
    if (deviation[0] < 8) {
        output.quality = Quality::blur;
        return output;
    }
    const auto paper = sample(blurSample, {30, 40, 360, 510});
    const float paperLight = percentile(paper, .9f), mid = percentile(paper, .5f);
    if (paperLight - mid > 90) {
        output.quality = paperLight >= 253 ? Quality::glare : Quality::shadow;
        return output;
    }
    cv::Mat normalized = normalizePaper(rectified);
    if (layout.dayOne) {
        cv::Mat closed, dark, streak;
        cv::morphologyEx(normalized, closed, cv::MORPH_CLOSE, cv::Mat::ones(1, 17, CV_8U));
        cv::subtract(closed, normalized, dark);
        cv::morphologyEx(dark, streak, cv::MORPH_OPEN, cv::Mat::ones(91, 1, CV_8U));
        cv::min(streak, 90, streak);
        cv::add(normalized, streak, normalized);
    }
    cv::Mat binary;
    cv::adaptiveThreshold(normalized, binary, 255, cv::ADAPTIVE_THRESH_GAUSSIAN_C, cv::THRESH_BINARY_INV, 39, 8);

    struct Shift { cv::Point2f offset{}; float score = 0; };
    std::vector<Shift> shifts(layout.rows.size());
    if (!layout.registrationReference.empty() && layout.registrationReference.size() == normalized.size()) {
        for (size_t i = 0; i < layout.rows.size(); ++i) {
            const auto& row = layout.rows[i];
            const auto left = (row.front().box.tl() + row.front().box.br()) * .5f;
            const auto right = (row.back().box.tl() + row.back().box.br()) * .5f;
            const cv::Rect patch(cvRound(left.x) - 9, cvRound(left.y) - 29,
                                 cvRound(right.x - left.x) + 19, 19);
            constexpr int margin = 18;
            const cv::Rect search(patch.x - margin, patch.y - margin,
                                  patch.width + 2*margin, patch.height + 2*margin);
            if ((search & cv::Rect({}, normalized.size())) != search) continue;
            const cv::Mat printed = layout.registrationReference(patch);
            cv::Scalar mean, variation;
            cv::meanStdDev(printed, mean, variation);
            if (variation[0] < 9) continue;
            cv::Mat score;
            cv::matchTemplate(normalized(search), printed, score, cv::TM_CCOEFF_NORMED);
            double peak;
            cv::Point at;
            cv::minMaxLoc(score, nullptr, &peak, nullptr, &at);
            shifts[i] = {{float(at.x - margin), float(at.y - margin)}, float(peak)};
        }
        const auto measured = shifts;
        for (size_t i = 0; i < measured.size(); ++i) {
            const size_t block = (i/20)*20;
            const size_t begin = std::max(block, i >= 2 ? i - 2 : 0);
            const size_t end = std::min({block+20, i+3, measured.size()});
            std::vector<float> x, y;
            for (size_t j = begin; j < end; ++j) {
                if (measured[j].score < .42f) continue;
                x.push_back(measured[j].offset.x);
                y.push_back(measured[j].offset.y);
            }
            if (x.size() < 2) {
                shifts[i] = {};
                continue;
            }
            const cv::Point2f median(percentile(x, .5f), percentile(y, .5f));
            if (measured[i].score < .48f || cv::norm(measured[i].offset - median) > 5) {
                shifts[i] = {median, .42f};
            }
        }
    }
    if (!layout.registrationReference.empty() && shifts.size() >= 12) {
        const auto reliable = std::count_if(shifts.begin(), shifts.end(),
            [](const Shift& shift) { return shift.score >= .42f; });
        if (reliable * 4 < static_cast<int>(shifts.size())) {
            output.quality = Quality::templateMismatch;
            return output;
        }
    }
    std::vector<std::vector<Evidence>> evidence;
    std::vector<float> darkLevels;
    int printed = 0;
    for (size_t i = 0; i < layout.rows.size(); ++i) {
        const auto& row = layout.rows[i];
        std::vector<Evidence> cells;
        for (const auto& bubble : row) {
            const auto cell = measure(normalized, binary, bubble.box + shifts[i].offset, layout.dayOne);
            cells.push_back(cell);
            darkLevels.push_back(cell.median);
            printed += cell.outline || cell.fill >= .25f;
        }
        evidence.push_back(std::move(cells));
    }
    if (printed * 8 < static_cast<int>(darkLevels.size())) {
        output.quality = Quality::templateMismatch;
        return output;
    }
    const float threshold = mode == Mode::native ? 30 : globalThreshold(std::move(darkLevels));
    for (size_t i = 0; i < evidence.size(); ++i) {
        const auto& cells = evidence[i];
        std::vector<int> ranks;
        for (size_t j = 0; j < cells.size(); ++j) ranks.push_back(static_cast<int>(j));
        std::stable_sort(ranks.begin(), ranks.end(), [&](int a, int b) {
            return layout.dayOne ? cells[a].breadth > cells[b].breadth : cells[a].fill > cells[b].fill;
        });
        int answer = classify(cells, ranks, layout.dayOne);
        if (mode != Mode::native) {
            const int other = alternative(cells, threshold);
            if (mode == Mode::alternative) answer = other;
            else if (answer != other) answer = -2;
        }
        std::vector<cv::Point2f> centers;
        std::vector<float> strengths;
        for (size_t j = 0; j < cells.size(); ++j) {
            const auto box = layout.rows[i][j].box + shifts[i].offset;
            centers.push_back((box.tl() + box.br()) * .5f);
            strengths.push_back(cells[j].fill);
        }
        if (answer == -3) {
            const auto printedMarks = std::count_if(cells.begin(), cells.end(), [&](const Evidence& cell) {
                return layout.dayOne ? cell.breadth >= 24 && cell.median >= 35 : cell.fill >= .36f;
            });
            if (printedMarks == 2 && crossedOut(normalized, centers[ranks[0]]) !=
                                     crossedOut(normalized, centers[ranks[1]])) answer = -4;
        }
        std::vector<cv::Point2f> paperCenters;
        if (diagnostics) paperCenters = centers;
        const float confidence = answer >= 0 ? std::max(0.f, strengths[ranks[0]] - strengths[ranks[1]]) : 0.f;
        cv::perspectiveTransform(centers, centers, fromPage);
        for (auto& center : centers) {
            center.x /= gray.cols;
            center.y /= gray.rows;
        }
        output.answers.push_back({answer, std::move(strengths), std::move(centers),
                                  std::move(paperCenters), confidence, shifts[i].score});
    }
    output.quality = Quality::ready;
    return output;
}
}
