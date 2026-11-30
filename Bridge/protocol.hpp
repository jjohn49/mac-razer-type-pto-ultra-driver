#pragma once

#include <sstream>
#include <string>
#include <string_view>

namespace protype::bridge {

enum class CommandKind { invalid, reset, key, pointer };

struct ParsedCommand {
  CommandKind kind = CommandKind::invalid;
  unsigned page = 0;
  unsigned usage = 0;
  unsigned down = 0;
  int x = 0;
  int y = 0;
  int wheel = 0;
  int hwheel = 0;
};

inline bool at_end(std::istringstream& input) {
  input >> std::ws;
  return input.eof();
}

inline ParsedCommand parse_line(std::string_view line) {
  if (line.size() > 100) return {};
  std::istringstream input{std::string(line)};
  char command = 0;
  if (!(input >> command)) return {};
  if (command == 'R') {
    if (!at_end(input)) return {};
    return ParsedCommand{.kind = CommandKind::reset};
  }
  if (command == 'K') {
    ParsedCommand parsed{.kind = CommandKind::key};
    if (!(input >> parsed.page >> parsed.usage >> parsed.down) || parsed.down > 1 || !at_end(input)) {
      return {};
    }
    return parsed;
  }
  if (command == 'P') {
    ParsedCommand parsed{.kind = CommandKind::pointer};
    if (!(input >> parsed.x >> parsed.y >> parsed.wheel) ||
        parsed.x < -127 || parsed.x > 127 ||
        parsed.y < -127 || parsed.y > 127 ||
        parsed.wheel < -127 || parsed.wheel > 127) {
      return {};
    }
    if (!at_end(input)) {
      if (!(input >> parsed.hwheel) || parsed.hwheel < -127 || parsed.hwheel > 127 || !at_end(input)) {
        return {};
      }
    }
    return parsed;
  }
  return {};
}

} // namespace protype::bridge
