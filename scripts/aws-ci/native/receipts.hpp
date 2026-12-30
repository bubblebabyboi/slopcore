#pragma once
#include "dispatch.hpp"
#include <set>

namespace ci {
// Check the saved plan independently at submission and publication time.
inline bool valid_plan(const json& row, bool complete) {
  const auto& lanes = row.at("lanes");
  const auto& builds = row.at("builds");
  if (!lanes.is_array() || !builds.is_object()) return false;
  std::set<std::string> names, ids;
  for (const auto& lane : lanes) {
    if (!lane.is_string() || !names.insert(lane.get<std::string>()).second) return false;
  }
  if (!names.count("rtl") || !names.count("vector")) return false;
  if (row.at("full").get<bool>()) {
    for (const auto& lane : all()) if (!names.count(lane)) return false;
  }
  for (const auto& [lane, value] : builds.items()) {
    if (!names.count(lane) || !value.is_string()) return false;
    const auto id = value.get<std::string>();
    const auto prefix = "slopcore-ci-" + lane.substr(0, lane.find('-')) + ":";
    if (id.rfind(prefix, 0) || id.size() <= prefix.size() || !ids.insert(id).second) return false;
  }
  return !complete || names.size() == ids.size();
}
}  // namespace ci
