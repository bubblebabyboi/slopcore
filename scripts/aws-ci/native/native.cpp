// Both the board-side client and AWS runtime use standard HTTPS and libcurl.
// Credentials stay in process memory and never appear in command arguments.
#include "native.hpp"
#include <curl/curl.h>
#include <chrono>
#include <cstdlib>
#include <iostream>
#include <memory>
#include <stdexcept>
#include <strings.h>
#include <vector>

namespace ci {
std::string env(const std::string& key) {
  const char* value = std::getenv(key.c_str());
  if (!value || !*value) throw std::runtime_error("Missing " + key);
  return value;
}
void log(const std::string& text) { std::cerr << text << '\n'; }
long long now_ms() {
  using namespace std::chrono;
  return duration_cast<milliseconds>(system_clock::now().time_since_epoch()).count();
}
namespace {
struct Response {
  std::string body, id;
  long status = 0;
};
size_t receive(char* data, size_t size, size_t count, void* user) {
  auto& body = static_cast<Response*>(user)->body;
  if (body.size() + size * count > 32 * 1024 * 1024) return 0;
  body.append(data, size * count);
  return size * count;
}
size_t header(char* data, size_t size, size_t count, void* user) {
  std::string line(data, size * count);
  const std::string prefix = "Lambda-Runtime-Aws-Request-Id:";
  if (!strncasecmp(line.c_str(), prefix.c_str(), prefix.size())) {
    auto start = line.find_first_not_of(" \t", prefix.size());
    if (start != std::string::npos)
      static_cast<Response*>(user)->id = line.substr(start, line.find_first_of("\r\n", start) - start);
  }
  return size * count;
}
Response request(const std::string& method, const std::string& url, std::vector<std::string> headers = {},
                 const std::string& body = "", const std::string& service = "", bool wait = false) {
  Response res;
  std::unique_ptr<CURL, decltype(&curl_easy_cleanup)> c(curl_easy_init(), curl_easy_cleanup);
  if (!c) throw std::runtime_error("Cannot initialize HTTPS");
  auto set = [&](CURLoption opt, auto value) {
    if (curl_easy_setopt(c.get(), opt, value) != CURLE_OK)
      throw std::runtime_error("Unsupported HTTP option");
  };
  set(CURLOPT_URL, url.c_str());
  set(CURLOPT_USERAGENT, "slopcore-ci");
  set(CURLOPT_CONNECTTIMEOUT, 8L);
  set(CURLOPT_TIMEOUT, wait ? 0L : 20L);
  set(CURLOPT_WRITEFUNCTION, receive);
  set(CURLOPT_HEADERFUNCTION, header);
  set(CURLOPT_WRITEDATA, &res);
  set(CURLOPT_HEADERDATA, &res);
  set(CURLOPT_ACCEPT_ENCODING, "");
  set(CURLOPT_NOSIGNAL, 1L);
  if (method != "GET") {
    set(CURLOPT_CUSTOMREQUEST, method.c_str());
    set(CURLOPT_POSTFIELDSIZE_LARGE, static_cast<curl_off_t>(body.size()));
    set(CURLOPT_POSTFIELDS, body.data());
  }
  if (!service.empty()) {
    auto scope = "aws:amz:us-east-1:" + service;
    set(CURLOPT_AWS_SIGV4, scope.c_str());
    set(CURLOPT_USERNAME, env("AWS_ACCESS_KEY_ID").c_str());
    set(CURLOPT_PASSWORD, env("AWS_SECRET_ACCESS_KEY").c_str());
    if (const char* session = std::getenv("AWS_SESSION_TOKEN"))
      headers.emplace_back(std::string("X-Amz-Security-Token: ") + session);
  }
  curl_slist* list = nullptr;
  for (const auto& h : headers) {
    if (h.find_first_of("\r\n") != std::string::npos) throw std::runtime_error("Invalid HTTP header");
    list = curl_slist_append(list, h.c_str());
  }
  std::unique_ptr<curl_slist, decltype(&curl_slist_free_all)> clean(list, curl_slist_free_all);
  set(CURLOPT_HTTPHEADER, list);
  auto code = curl_easy_perform(c.get());
  if (code != CURLE_OK) throw std::runtime_error(curl_easy_strerror(code));
  curl_easy_getinfo(c.get(), CURLINFO_RESPONSE_CODE, &res.status);
  if (res.status < 200 || res.status >= 300) {
    std::string reason;
    auto err = json::parse(res.body, nullptr, false);
    if (err.is_object() && err.contains("__type") && err["__type"].is_string()) {
      auto type = err["__type"].get<std::string>();
      reason = " " + type.substr(type.rfind('#') + 1, 80);
    }
    throw std::runtime_error("HTTP " + std::to_string(res.status) + reason);
  }
  return res;
}
json parse(const std::string& body) {
  auto value = json::parse(body, nullptr, false);
  if (value.is_discarded()) throw std::runtime_error("Invalid JSON response");
  return value;
}
}  // namespace
json github_api(const std::string& path, const std::string& token, const json& data) {
  if (path.empty() || path[0] != '/' || path.find("..") != std::string::npos)
    throw std::runtime_error("Invalid Slopcore endpoint");
  std::vector<std::string> headers = {"Accept: application/vnd.github+json",
                                      "Content-Type: application/json"};
  if (!token.empty()) headers.push_back("Authorization: Bearer " + token);
  const std::string base = "https://api.github.com/repos/bubblebabyboi/slopcore";
  return parse(
      request(data.is_null() ? "GET" : "POST", base + path, headers, data.is_null() ? "" : data.dump()).body);
}
json github(const std::string& path) { return github_api(path, "", nullptr); }
json aws(const std::string& service, const std::string& action, const json& payload) {
  static const std::map<std::string, std::string> prefix{{"codebuild", "CodeBuild_20161006"},
                                                         {"dynamodb", "DynamoDB_20120810"},
                                                         {"logs", "Logs_20140328"},
                                                         {"secretsmanager", "secretsmanager"}};
  const auto type = service == "dynamodb" ? "1.0" : "1.1";
  const auto url = "https://" + service + ".us-east-1.amazonaws.com/";
  const std::vector<std::string> headers = {"X-Amz-Target: " + prefix.at(service) + "." + action,
                                            std::string("Content-Type: application/x-amz-json-") + type};
  return parse(request("POST", url, headers, payload.dump(), service).body);
}
void put_object(const std::string& key, const std::string& body, const std::string& type,
                const std::string& cache) {
  const auto url = "https://" + env("BUCKET") + ".s3.us-east-1.amazonaws.com/" + key;
  request("PUT", url,
          {"Content-Type: " + type, "Cache-Control: " + cache, "X-Amz-Content-Sha256: UNSIGNED-PAYLOAD"},
          body, "s3");
}
int runtime(json (*handler)()) {
  const auto endpoint = "http://" + env("AWS_LAMBDA_RUNTIME_API") + "/2018-06-01/runtime/invocation/";
  while (true) {
    const auto event = request("GET", endpoint + "next", {}, "", "", true);
    if (event.id.empty()) throw std::runtime_error("Missing invocation ID");
    const auto path = endpoint + event.id;
    std::string body, suffix;
    try {
      body = handler().dump();
      suffix = "/response";
    } catch (const json::exception&) {
      body = R"({"errorType":"InvalidData","errorMessage":"Unexpected data format"})";
      suffix = "/error";
    } catch (const std::exception& e) {
      body = json{{"errorType", "ControllerError"}, {"errorMessage", e.what()}}.dump();
      suffix = "/error";
    }
    request("POST", path + suffix, {"Content-Type: application/json"}, body);
  }
}
}  // namespace ci
