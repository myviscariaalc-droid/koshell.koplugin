--[[--
A tiny test runner: no dependencies, clear failures.

    local runner = require("runner")
    runner.test("something works", function(t)
      t:eq(actual, expected, "a helpful note")
    end)
    runner.report()
]]

local Runner = {}
Runner.passed = 0
Runner.failed = 0
Runner.failures = {}
Runner.current = nil

--- t:eq(actual, expected, note) — plain equality.
--- t:check(condition, note) — a truth check.
--- t:contains(text, needle, note) — substring.
--- t:not_contains(text, needle, note)
function Runner.new_case(name)
  local case = { name = name }
  function case:eq(actual, expected, note)
    if actual == expected then
      Runner.passed = Runner.passed + 1
    else
      Runner.fail("eq failed" .. (note and (" (" .. note .. ")") or "")
        .. "\n      expected: " .. tostring(expected) .. "\n      actual:   " .. tostring(actual))
    end
  end
  function case:check(condition, note)
    if condition then
      Runner.passed = Runner.passed + 1
    else
      Runner.fail("check failed" .. (note and (": " .. note) or ""))
    end
  end
  function case:contains(text, needle, note)
    text = tostring(text or "")
    if text:find(needle, 1, true) then
      Runner.passed = Runner.passed + 1
    else
      Runner.fail("expected to find " .. string.format("%q", needle)
        .. (note and (" (" .. note .. ")") or "")
        .. "\n      in: " .. string.format("%q", text:sub(1, 400)))
    end
  end
  function case:not_contains(text, needle, note)
    text = tostring(text or "")
    if not text:find(needle, 1, true) then
      Runner.passed = Runner.passed + 1
    else
      Runner.fail("did not expect to find " .. string.format("%q", needle)
        .. (note and (" (" .. note .. ")") or ""))
    end
  end
  return case
end

function Runner.fail(message)
  Runner.failed = Runner.failed + 1
  Runner.failures[#Runner.failures + 1] =
    (Runner.current and ("[" .. Runner.current .. "] ") or "") .. message
end

function Runner.test(name, body)
  Runner.current = name
  local case = Runner.new_case(name)
  local ok, err = pcall(body, case)
  if not ok then
    Runner.fail("the test itself raised: " .. tostring(err))
  end
  Runner.current = nil
end

function Runner.group(title)
  io.write("\n" .. title .. "\n")
end

function Runner.report()
  io.write("\n" .. string.rep("-", 70) .. "\n")
  if Runner.failed == 0 then
    io.write(string.format("OK: %d checks passed\n", Runner.passed))
    return 0
  end
  io.write(string.format("%d checks passed, %d FAILED\n\n", Runner.passed, Runner.failed))
  for _, failure in ipairs(Runner.failures) do
    io.write("  * " .. failure .. "\n")
  end
  return 1
end

return Runner
