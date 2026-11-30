#include <cassert>
#include <iostream>
#include <string>
#include "../../Bridge/protocol.hpp"

using protype::bridge::CommandKind;
using protype::bridge::parse_line;

int main() {
  // Empty, whitespace-only, unknown, and oversized lines must be rejected safely.
  assert(parse_line("").kind == CommandKind::invalid);
  assert(parse_line("   \t  ").kind == CommandKind::invalid);
  assert(parse_line("X 1 2 3").kind == CommandKind::invalid);
  assert(parse_line(std::string(101, 'R')).kind == CommandKind::invalid);

  // Reset command.
  assert(parse_line("R").kind == CommandKind::reset);
  assert(parse_line("  R  ").kind == CommandKind::reset);
  assert(parse_line("R extra").kind == CommandKind::invalid);

  // Key commands.
  {
    auto cmd = parse_line("K 7 4 1");
    assert(cmd.kind == CommandKind::key);
    assert(cmd.page == 7 && cmd.usage == 4 && cmd.down == 1);
  }
  {
    auto cmd = parse_line("K 12 233 0");
    assert(cmd.kind == CommandKind::key);
    assert(cmd.page == 12 && cmd.usage == 233 && cmd.down == 0);
  }
  assert(parse_line("K 7 4 2").kind == CommandKind::invalid);
  assert(parse_line("K 7 4").kind == CommandKind::invalid);
  assert(parse_line("K 7 4 1 extra").kind == CommandKind::invalid);

  // Pointer commands (3-arg backwards-compatible and 4-arg horizontal scroll).
  {
    auto cmd = parse_line("P -127 127 5");
    assert(cmd.kind == CommandKind::pointer);
    assert(cmd.x == -127 && cmd.y == 127 && cmd.wheel == 5 && cmd.hwheel == 0);
  }
  {
    auto cmd = parse_line("P 10 -20 3 -127");
    assert(cmd.kind == CommandKind::pointer);
    assert(cmd.x == 10 && cmd.y == -20 && cmd.wheel == 3 && cmd.hwheel == -127);
  }
  assert(parse_line("P 128 0 0").kind == CommandKind::invalid);
  assert(parse_line("P 0 -128 0").kind == CommandKind::invalid);
  assert(parse_line("P 0 0 128").kind == CommandKind::invalid);
  assert(parse_line("P 0 0 0 128").kind == CommandKind::invalid);
  assert(parse_line("P 0 0 0 -128").kind == CommandKind::invalid);
  assert(parse_line("P 0 0 0 0 extra").kind == CommandKind::invalid);

  std::cout << "Bridge protocol tests passed.\n";
  return 0;
}
