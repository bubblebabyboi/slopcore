#include "client.hpp"
#include <curl/curl.h>
#include <iostream>

int main(int argc, char** argv) {
  if (argc != 4) {
    std::cerr << "Usage: slopcore-ci plan SHA LANE\n"
                 "       slopcore-ci submit SHA LANE\n"
                 "       slopcore-ci status SHA BUILD_ID\n"
                 "Status exits 0 for success, 1 for failure, 2 for an error, 3 while running.\n";
    return 2;
  }
  if (curl_global_init(CURL_GLOBAL_DEFAULT) != CURLE_OK) return 2;
  int code = 2;
  try {
    const auto result = ci::client::run(argv[1], argv[2], argv[3], ci::now_ms(), ci::aws);
    std::cout << result.text << '\n';
    code = result.code;
  } catch (const ci::json::exception&) {
    std::cerr << "slopcore-ci: malformed CodeBuild response\n";
  } catch (const std::exception& e) {
    std::cerr << "slopcore-ci: " << e.what() << '\n';
  }
  curl_global_cleanup();
  return code;
}
