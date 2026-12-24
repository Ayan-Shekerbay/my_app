#include "omr.hpp"
#include <opencv2/imgcodecs.hpp>
#include <algorithm>
#include <fstream>
#include <iomanip>
#include <iostream>

namespace {
bool loadLayout(const char* path, bilim::Layout& layout) {
    std::ifstream input(path);
    int dayOne, rows;
    if (!(input >> layout.page.width >> layout.page.height >> dayOne >> rows) || rows < 1 || rows > 120)
        return false;
    layout.page.width *= 3;
    layout.page.height *= 3;
    layout.dayOne = dayOne != 0;
    layout.qr = layout.dayOne ? cv::Rect2f(478*3, 88*3, 67*3, 62*3)
                              : cv::Rect2f(475*3, 81.5*3, 70*3, 70*3);
    for (auto& anchor : layout.anchors) {
        if (!(input >> anchor.x >> anchor.y)) return false;
        anchor *= 3;
    }
    for (int i = 0; i < rows; ++i) {
        std::vector<bilim::Bubble> row;
        for (int j = 0; j < 4; ++j) {
            float x0, y0, x1, y1;
            if (!(input >> x0 >> y0 >> x1 >> y1)) return false;
            row.push_back({{3*x0, 3*y0, 3*(x1-x0), 3*(y1-y0)}});
        }
        layout.rows.push_back(row);
    }
    return true;
}
}

int main(int argc, char** argv) {
    if (argc < 3 || argc > 5) {
        std::cerr << "Usage: scan_sample frame.png layout.txt [--preview | reference.png [diagnostics-prefix]]\n";
        return 2;
    }
    bilim::Layout layout;
    if (!loadLayout(argv[2], layout)) return 2;
    const auto image = cv::imread(argv[1], cv::IMREAD_GRAYSCALE);
    if (image.empty()) return 2;
    if (argc == 4 && std::string(argv[3]) == "--preview") {
        const auto result = bilim::analyze(image, layout, bilim::Mode::native, false, true);
        std::cout << int(result.quality) << '\n';
        return 0;
    }
    if (argc >= 4) {
        layout.registrationReference = cv::imread(argv[3], cv::IMREAD_GRAYSCALE);
        if (layout.registrationReference.empty()) return 2;
    }
    for (const auto mode : {bilim::Mode::native, bilim::Mode::hybrid}) {
        const auto result = bilim::analyze(image, layout, mode, false, false, argc == 5);
        std::cout << int(mode) << ',' << int(result.quality) << ',' << result.answers.size() << ',';
        int uncertain = 0, blank = 0, registered = 0;
        for (const auto& answer : result.answers) {
            uncertain += answer.code < -1;
            blank += answer.code == -1;
            registered += answer.registration > 0;
        }
        std::cout << uncertain << ',' << blank << ',' << registered << ',';
        for (const auto& answer : result.answers) {
            std::cout << (answer.code >= 0 ? char('A' + answer.code) : answer.code == -1 ? '-' : '?');
        }
        std::cout << '\n';
        if (argc == 5 && mode == bilim::Mode::native) {
            const std::string prefix = argv[4];
            if (!result.qr.empty()) cv::imwrite(prefix + "-qr.png", result.qr);
            if (!result.rectified.empty()) cv::imwrite(prefix + "-rectified.png", result.rectified);
            for (const auto marker : result.markerCenters) {
                std::cout << "marker " << std::fixed << std::setprecision(4) << marker.x << ' ' << marker.y << '\n';
            }
        }
    }
}
