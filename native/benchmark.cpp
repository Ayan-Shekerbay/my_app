#include "omr.hpp"
#include <opencv2/imgproc.hpp>
#if CV_VERSION_MAJOR >= 5
#include <opencv2/geometry/2d.hpp>
#endif
#include <opencv2/imgcodecs.hpp>
#include <fstream>
#include <iostream>
#include <string>
#include <array>

using namespace bilim;

Layout fixture() {
    Layout layout;
    layout.page = {1785, 2526};
    layout.anchors = {{{102, 102}, {1683, 102}, {102, 2424}, {1683, 2424}}};
    layout.dayOne = false;
    for (int question = 0; question < 20; ++question) {
        std::vector<Bubble> row;
        for (int option = 0; option < 4; ++option) {
            row.push_back({{float(192 + option * 45), float(597 + question * 81), 33, 24}});
        }
        layout.rows.push_back(row);
    }
    return layout;
}

int expected(int row) {
    if (row == 0) return -1;
    if (row == 1) return -3;
    if (row == 2) return -2;
    return row % 4;
}

cv::Mat form(const Layout& layout, bool erasedMark = false) {
    cv::Mat page(layout.page, CV_8UC1, cv::Scalar(250));
    for (const auto& anchor : layout.anchors) {
        cv::rectangle(page, anchor - cv::Point2f(27, 27), anchor + cv::Point2f(27, 27),
                      cv::Scalar(15), cv::FILLED);
    }
    cv::putText(page, "BILIM OMR", {180, 200}, cv::FONT_HERSHEY_SIMPLEX, 2, cv::Scalar(20), 5);
    for (size_t i = 0; i < layout.rows.size(); ++i) {
        for (size_t j = 0; j < layout.rows[i].size(); ++j) {
            const auto box = layout.rows[i][j].box;
            const cv::Point center((box.tl() + box.br()) * .5f);
            const int answer = expected(i);
            const bool filled = answer == int(j) || (answer == -3 && (j == 0 || j == 2));
            cv::ellipse(page, center, {16, 11}, 0, 0, 360, cv::Scalar(30),
                        filled ? cv::FILLED : 2, cv::LINE_AA);
            if (answer == -2 && j == 1) {
                if (erasedMark) {
                    cv::ellipse(page, center, {12, 7}, 0, 0, 360, cv::Scalar(221), cv::FILLED);
                } else {
                    cv::line(page, center - cv::Point(1, 6), center + cv::Point(1, 6), cv::Scalar(130), 2);
                }
            }
        }
    }
    return page;
}

cv::Mat frame(const cv::Mat& page, int scenario) {
    const std::array<cv::Point2f, 4> source{{{0, 0}, {1785, 0}, {0, 2526}, {1785, 2526}}};
    const std::array<cv::Point2f, 4> flat{{{74, 64}, {824, 64}, {74, 1125}, {824, 1125}}};
    const std::array<cv::Point2f, 4> tilted{{{110, 55}, {815, 112}, {60, 1145}, {853, 1090}}};
    cv::Mat image;
    cv::warpPerspective(page, image, cv::getPerspectiveTransform(source.data(),
      (scenario == 0 ? flat : tilted).data()), {900, 1200}, cv::INTER_AREA, cv::BORDER_CONSTANT, 160);
    if (scenario == 2) {
        for (int y = 0; y < image.rows; ++y) {
            for (int x = 0; x < image.cols; ++x) {
                image.at<unsigned char>(y, x) *= .68 + .32 * x / image.cols;
            }
        }
    }
    if (scenario == 3) cv::GaussianBlur(image, image, {37, 37}, 11);
    return image;
}

int legacy(const char* imagePath, const char* layoutPath) {
    std::ifstream input(layoutPath);
    Layout layout;
    int dayOne, rows;
    if (!(input >> layout.page.width >> layout.page.height >> dayOne >> rows) ||
        rows < 1 || rows > 120) return 2;
    layout.page.width *= 3;
    layout.page.height *= 3;
    layout.dayOne = dayOne != 0;
    for (auto& anchor : layout.anchors) {
        input >> anchor.x >> anchor.y;
        anchor *= 3;
    }
    for (int i = 0; i < rows; ++i) {
        std::vector<Bubble> row;
        for (int j = 0; j < 4; ++j) {
            float x0, y0, x1, y1;
            if (!(input >> x0 >> y0 >> x1 >> y1)) return 2;
            row.push_back({{3 * x0, 3 * y0, 3 * (x1 - x0), 3 * (y1 - y0)}});
        }
        layout.rows.push_back(row);
    }
    const auto sheet = cv::imread(imagePath, cv::IMREAD_GRAYSCALE);
    if (sheet.empty()) return 2;
    bool success = true;
    for (int mode = 0; mode < 3; ++mode) {
        const auto scan = analyze(frame(sheet, 1), layout, static_cast<Mode>(mode), false);
        int exact = 0, review = 0, wrong = 0;
        for (size_t i = 0; i < scan.answers.size(); ++i) {
            const int target = i % 9 == 0 ? -1 : i % 9 == 1 ? -3 : i % 4;
            const int code = scan.answers[i].code;
            if (code == target) ++exact;
            else if (code < -1) ++review;
            else ++wrong;
        }
        std::cout << imagePath << ", mode=" << mode << ", quality=" << int(scan.quality)
                  << ", exact=" << exact << ", review=" << review << ", wrong=" << wrong << '\n';
        if (mode == 0) success = scan.quality == Quality::ready && wrong == 0;
    }
    return success ? 0 : 1;
}

int main(int argc, char** argv) {
    if (argc == 3) return legacy(argv[1], argv[2]);
    const auto layout = fixture();
    const auto sheet = form(layout);
    bool success = true;
    std::cout << "scenario,mode,quality,exact,review_instead_of_mark,out_of,unsafe_auto_answers\n";
    for (int scenario = 0; scenario < 5; ++scenario) {
        for (int mode = 0; mode < 3; ++mode) {
            const auto input = scenario == 4 ? form(layout, true) : sheet;
            const auto scan = analyze(frame(input, scenario), layout, static_cast<Mode>(mode), false);
            size_t exact = 0, review = 0, wrong = 0;
            for (size_t i = 0; i < scan.answers.size(); ++i) {
                const int code = scan.answers[i].code;
                const int target = expected(i);
                if (code == target) ++exact;
                else if (code == -2) ++review;
                else ++wrong;
            }
            if (scenario == 3) {
                success &= scan.quality != Quality::ready;
            } else if (scenario != 4 || mode == int(Mode::hybrid)) {
                success &= scan.quality == Quality::ready && exact + review == 20 && wrong == 0;
            }
            std::cout << scenario << ',' << mode << ',' << int(scan.quality) << ',' <<
              exact << ',' << review << ',' << scan.answers.size() << ',' << wrong << '\n';
            if (wrong > 0) {
                for (size_t i = 0; i < scan.answers.size(); ++i) {
                    const int code = scan.answers[i].code;
                    if (code != expected(i) && code != -2) {
                        std::cerr << "scenario " << scenario << ", mode " << mode <<
                          ", row " << i + 1 << ": " << code << " (expected " << expected(i) << ")\n";
                    }
                }
            }
        }
    }
    return success ? 0 : 1;
}
