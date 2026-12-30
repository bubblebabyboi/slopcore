#include "native.hpp"
#include <curl/curl.h>
#include <iostream>
#include <stdexcept>
#if defined(CI_REPORT)
#include "report.hpp"
#define ENTRY ci::report
#elif defined(CI_PUBLISH)
#include "publish.hpp"
#define ENTRY ci::publish
#elif defined(CI_PR)
#include "pr.hpp"
#define ENTRY ci::pr
#elif defined(CI_DISPATCH)
#include "dispatch.hpp"
#define ENTRY ci::dispatch
#else
#error Select a controller
#endif

int main() {
  if (curl_global_init(CURL_GLOBAL_DEFAULT) != CURLE_OK) return 1;
  try {
    return ci::runtime(ENTRY);
  } catch (const std::exception&) {
    std::cerr << "Runtime stopped\n";
    return 1;
  }
}
