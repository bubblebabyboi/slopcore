#pragma once
#include <nlohmann/json.hpp>
#include <string>

namespace ci {
using json = nlohmann::json;
std::string env(const std::string& key);
long long now_ms();
void log(const std::string& text);
json github(const std::string& path);
json aws(const std::string& service, const std::string& action, const json& payload);
void put_object(const std::string& key, const std::string& body, const std::string& type,
                const std::string& cache);
json github_api(const std::string& path, const std::string& token, const json& data);
int runtime(json (*handler)());
}  // namespace ci
