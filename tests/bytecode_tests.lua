-- Executes LuaForge-generated Lua 5.4 bytecode and compares its output with
-- running the original source in the host Lua 5.4 interpreter.
-- Usage (from the repository root): lua tests/bytecode_tests.lua

package.path = "./?.lua;" .. package.path

local Lexer = require("src.lexer.lexer")
local Parser = require("src.parser.parser")
local Optimizer = require("src.optimizer.optimizer")
local Lua54 = require("src.codegen.lua54")
local Listing = require("src.codegen.codegen")

local function parse(source, level)
    local ast = Parser.new(Lexer.new(source):tokenize()):parse()
    if level and level > 0 then
        local opt = Optimizer.new()
        ast = opt:constant_folding(ast)
        ast = opt:dead_code_elimination(ast)
        if level >= 2 then ast = opt:peephole_optimization(ast) end
    end
    return ast
end

local function compile(source, level, strip)
    return Lua54.compile(parse(source, level), { chunkname = "=test", strip = strip })
end

-- Runs a chunk with a private environment; returns its printed output
-- followed by the error message, if any
local function run(chunk, mode)
    local lines = {}
    local env = setmetatable({}, { __index = _G })
    env.print = function(...)
        local parts = table.pack(...)
        for i = 1, parts.n do parts[i] = tostring(parts[i]) end
        lines[#lines + 1] = table.concat(parts, "\t")
    end
    local fn, err = load(chunk, "=test", mode, env)
    if not fn then return nil, "load error: " .. tostring(err) end
    local ok, rerr = pcall(fn)
    if not ok then
        lines[#lines + 1] = "error: " .. tostring(rerr)
    end
    -- Table addresses differ between runs
    return (table.concat(lines, "\n"):gsub("0x%x+", "0x?"))
end

local function check(source, level, strip)
    local expected, eerr = run(source, "t")
    assert(expected, "reference run failed: " .. tostring(eerr))
    local bytecode = compile(source, level, strip)
    assert(bytecode:sub(1, 5) == "\27Lua\x54", "missing Lua 5.4 header")
    local actual, aerr = run(bytecode, "b")
    assert(actual, aerr)
    if actual ~= expected then
        error(("output mismatch\n--- expected ---\n%s\n--- got ---\n%s"):format(expected, actual), 0)
    end
end

local function read_file(path)
    local f = assert(io.open(path, "r"))
    local s = f:read("*a")
    f:close()
    return s
end

local PROGRAMS = {}

PROGRAMS.arithmetic = [[
local a, b = 7, 2
print(a + b, a - b, a * b, a / b, a % b, a ^ b, -a, a // b, -a // b, 7.5 // 2)
print(1.5 + 2, 3 % -2, 2^0.5 > 1.41, 0x10, 0xff, 1e3, 2.5e-1, 0x1p4, .5)
print("x" .. 1 .. "y" .. 2.5, #"hello", "10" + 5, "3" * "4")
print(5 & 3, 5 | 3, 5 ~ 3, ~5, 1 << 4, 256 >> 4, 3.0 | 0, -1 >> 63)
print(math.maxinteger + 1 == math.mininteger, 9007199254740993, 1 // 0.0)
]]

PROGRAMS.comparisons = [[
local a, b = 3, 5
print(a < b, a > b, a <= 3, b >= 6, a == 3, a ~= 3, "a" < "b", 1 == 1.0)
print(a and b, nil and 1, false or "d", a or b, not a, not nil)
print(1 < 2 == true, not 1 == 2, 2 ^ 3 ^ 2, -2 ^ 2, (2 + 3) * 4)
]]

PROGRAMS.strings = [===[
local s = "tab\tnew\\line \"quoted\" \65\066\x43 \u{48}\u{20AC} \z
           continued"
print(s, #s)
print('single \'quotes\'', [[long
string]], [=[with ]] inside]=])
--[[ long
comment ]] print("after long comment")
--[==[ another
]==]
print(("x"):rep(3), ("%d-%s"):format(42, "ok"), #[[]])
]===]

PROGRAMS.control_flow = [[
local n = 0
for i = 1, 10 do
    if i % 2 == 0 then n = n + i elseif i == 5 then n = n + 100 else n = n - 1 end
end
print(n)
for i = 10, 1, -3 do print("down", i) end
for i = 1, 0 do print("never") end
for x = 0.5, 2 do print("float", x) end
local w = 0
while true do
    w = w + 1
    if w > 4 then break end
end
print("w", w)
local r = 0
repeat
    local inner = r * 2
    r = r + 1
until inner >= 6
print("r", r)
do
    local scoped = "inside do"
    print(scoped)
end
print(scoped)
for i = 1, 3 do
    for j = 1, 3 do
        if j == 2 then break end
        print(i, j)
    end
end
]]

PROGRAMS.goto_and_labels = [[
for i = 1, 5 do
    if i % 2 == 0 then goto continue end
    local msg = "odd " .. i
    print(msg)
    ::continue::
end
local k = 0
::top::
k = k + 1
if k < 3 then goto top end
print("k", k)
do
    goto skip
    print("skipped")
    ::skip::
end
local fns = {}
local j = 1
::again::
do
    local captured = j
    fns[j] = function() return captured end
end
j = j + 1
if j <= 3 then goto again end
print(fns[1](), fns[2](), fns[3]())
]]

PROGRAMS.functions = [[
local function fact(n) if n <= 1 then return 1 end return n * fact(n - 1) end
function fib(n) if n < 2 then return n end return fib(n - 1) + fib(n - 2) end
local function pair(a, b) return b, a end
local x, y = pair(1, 2)
print(fact(10), fib(15), x, y)
print(pair(3, 4))
local function none() end
local p, q = none()
print(p, q, (pair(5, 6)))
print(select("#", pair(pair(5, 6))), select("#", (pair(5, 6))))
local add = function(a, b) return a + b end
print(add(2, 3), (function(v) return v * 2 end)(21))
local function apply(f, ...) return f(...) end
print(apply(math.max, 4, 9, 2), apply(add, 1, 1))
]]

PROGRAMS.varargs = [[
local function count(...) return select("#", ...) end
local function first(...) local a = ... return a end
local function all(...) return ... end
local function pack(...) return { ... } end
local function mid(a, ...) local t = { n = select("#", ...), ... } return a, t.n, t[1] end
print(count(), count(nil, nil), count(1, 2, 3), first(7, 8), all(1, 2, 3))
print(#pack(1, 2, 3, 4), mid(1, 2, 3), (all(4, 5)))
local function sum(...)
    local s = 0
    for _, v in ipairs({ ... }) do s = s + v end
    return s
end
print(sum(1, 2, 3, 4, 5))
print(...)
]]

PROGRAMS.closures = [[
local function counter()
    local c = 0
    return function() c = c + 1 return c end
end
local f, g = counter(), counter()
f() f()
print(f(), g())
local fns = {}
for i = 1, 3 do fns[i] = function() return i * 10 end end
print(fns[1](), fns[2](), fns[3]())
local k = 1
while k <= 2 do
    local v = k
    fns[k] = function() return v end
    k = k + 1
end
print(fns[1](), fns[2]())
local acc = {}
for _, name in ipairs({ "a", "b" }) do
    acc[#acc + 1] = function() return name end
end
print(acc[1](), acc[2]())
local function outer()
    local x = 1
    local function mid()
        local function inner() x = x + 1 return x end
        return inner
    end
    return mid()
end
local inc = outer()
inc()
print(inc())
]]

PROGRAMS.tables = [[
local t = { 10, 20, 30, name = "lua", ["key"] = 5, [1 + 1] = "ignored"; 40 }
t.extra = t[1] + t[2]
t[5] = #t
print(t[1], t[2], t[4], t[5], t.name, t.key, t.extra, #t)
local m = { {1, 2}, {3, 4} }
print(m[2][1] + m[1][2])
local function three() return 1, 2, 3 end
print(#{ three() }, #{ three(), three() }, #{ (three()) })
local big = {}
for i = 1, 300 do big[i] = i end
local lit = { 1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,
              31,32,33,34,35,36,37,38,39,40,41,42,43,44,45,46,47,48,49,50,51,52,53,54,55 }
print(#big, #lit, lit[55])
local nested = { a = { b = { c = "deep" } } }
nested.a.b.d = nested.a.b.c .. "er"
print(nested.a.b.d, nested["a"]["b"].c)
]]

PROGRAMS.generic_for = [[
local t = { 10, 20, 30 }
for i, v in ipairs(t) do print(i, v) end
local keys = {}
for k in pairs({ x = 1, y = 2, z = 3 }) do keys[#keys + 1] = k end
table.sort(keys)
print(table.concat(keys, ","))
for w in string.gmatch("one two three", "%a+") do print(w) end
local function range(n)
    local i = 0
    return function() i = i + 1 if i <= n then return i end end
end
for i in range(3) do print("range", i) end
for i, v in ipairs(t) do
    if v == 20 then break end
    print("before break", i)
end
for k, v in next, { "a" } do print(k, v) end
]]

PROGRAMS.methods_and_oop = [[
local Account = {}
Account.__index = Account
function Account.new(balance)
    return setmetatable({ balance = balance or 0 }, Account)
end
function Account:deposit(v) self.balance = self.balance + v return self end
function Account:get() return self.balance end
local acc = Account.new(100)
acc:deposit(50):deposit(25)
print(acc:get(), acc.balance)
local s = "Hello"
print(s:upper(), s:len(), s:sub(2, 3), ("abc"):byte(1, -1))
local obj = { name = "obj", greet = function(self, other) return self.name .. " greets " .. other end }
print(obj:greet("you"), obj.greet(obj, "me"))
local Vec = {}
Vec.__index = Vec
Vec.__add = function(a, b) return setmetatable({ x = a.x + b.x }, Vec) end
Vec.__tostring = function(v) return "Vec(" .. v.x .. ")" end
Vec.__lt = function(a, b) return a.x < b.x end
Vec.__concat = function(a, b) return tostring(a) .. tostring(b) end
local v1, v2 = setmetatable({ x = 1 }, Vec), setmetatable({ x = 2 }, Vec)
print(tostring(v1 + v2), v1 < v2, v1 .. v2)
print(string.format("%5.2f|%-3s|", 3.14159, "a"), #"x" == 1)
]]

PROGRAMS.assignments = [[
local a, b, c = 1, 2
print(a, b, c)
a, b = b, a
print(a, b)
local t = { 1, 2 }
local i = 1
i, t[i] = i + 1, 20
print(i, t[1], t[2])
x, y, z = (function() return 7, 8, 9 end)()
print(x, y, z)
local p, q = 1
print(p, q)
local u, v = 1, 2, print("evaluated extra")
print(u, v)
local h = {}
h.a, h.b = "A", "B"
print(h.a, h.b)
]]

PROGRAMS.attributes = [[
local limit <const> = 10
local name <const> = "fixed"
print(limit * 2, name)
do
    local closed <close> = setmetatable({}, { __close = function() print("closed!") end })
    print("inside")
end
print("after")
local function f()
    local res <close> = setmetatable({}, { __close = function() print("closed in f") end })
    return "returned"
end
print(f())
for i = 1, 2 do
    local c <close> = setmetatable({}, { __close = function() print("close", i) end })
end
]]

PROGRAMS.globals_and_env = [[
greeting = "Hello"
local name = "LuaForge"
print(greeting .. ", " .. name .. "!", string.upper(name), string.rep("ab", 3))
print(math.max(3, 9, 4), tostring(nil), type(print), math.pi > 3)
a_very_long_global_variable_name_longer_than_forty_chars = 42
print(a_very_long_global_variable_name_longer_than_forty_chars)
local function with_env()
    local _ENV = { print = print, value = "from custom env" }
    print(value)
    newglobal = 1
    return _ENV
end
print(with_env().newglobal, newglobal)
]]

-- Optimizations must not change results
PROGRAMS.optimizer_safety = [[
local s = "5"
print(s + 0, s * 1, math.type(s + 0))
print(5 and true, nil or false, false and nil, true or nil)
local inf = math.huge
print(inf * 0 ~= inf * 0, 7 // 2, 7.0 // 2, -0.0)
local calls = 0
local function f() calls = calls + 1 return 1, 2 end
local r = f() * 0
local z = f() and false
print(calls, r, z, 1 == 1.0, "a" < "b", 2^53 + 1)
print(false or f())
print(true and f())
if true then local scoped = 1 end
print(scoped)
if false then print("dead") else local other = 2 print(other) end
print(other)
while false do print("never") end
print(pcall(function_does_not_exist))
]]

-- Runtime errors must report the same line numbers as the reference compiler
PROGRAMS.error_lines = [[
local t = nil
local function bad()
    local x = 1
    return x + t.field
end
print(pcall(bad))
print(pcall(function()
    local s = {}
    return s.a.b
end))
print(pcall(function() return 1 + {} end))
print(pcall(function() local u = undefined_function() end))
print(select(2, pcall(error, "custom")))
local function deep()
    error("boom")
end
print(pcall(deep))
undefined_global()
]]

-- Programs that must be rejected at compile time, like the reference parser does
local INVALID = {
    "local x = ",
    "x = = 1",
    "if x then",
    "return 1 print(2)",
    "goto nowhere",
    "do goto l1 local a ::l1:: print(a) end",
    "::dup:: ::dup::",
    "local c <const> = 1; c = 2",
    "function f() return ... end",
    "break",
    "local s = 'unterminated",
    "x = 3 +",
    "f() = 1",
    "local a <foo> = 1",
}

local passed, failed = 0, 0
local function test(name, fn)
    local ok, err = pcall(fn)
    if ok then
        passed = passed + 1
        print("[PASS] " .. name)
    else
        failed = failed + 1
        print("[FAIL] " .. name .. ": " .. tostring(err))
    end
end

local names = {}
for name in pairs(PROGRAMS) do names[#names + 1] = name end
table.sort(names)
for _, name in ipairs(names) do
    for level = 0, 2 do
        test(("%s -O %d"):format(name, level), function() check(PROGRAMS[name], level) end)
    end
    -- Stripped chunks have no line numbers or variable names, so error
    -- messages differ from the reference (as with 'luac -s')
    if name ~= "error_lines" then
        test(name .. " stripped", function() check(PROGRAMS[name], 0, true) end)
    end
    test(name .. " listing", function() assert(#Listing.generate(parse(PROGRAMS[name])) > 0) end)
end

for _, example in ipairs({ "simple", "optimization_test", "advanced" }) do
    for level = 0, 2 do
        test(("examples/%s.lua -O %d"):format(example, level), function()
            check(read_file("examples/" .. example .. ".lua"), level)
        end)
    end
end

for _, source in ipairs(INVALID) do
    test("rejects: " .. source, function()
        assert(not load(source), "reference accepts it")
        local ok = pcall(compile, source)
        assert(not ok, "LuaForge accepted invalid code")
    end)
end

-- The compiler compiles itself: each module must still work as bytecode
for _, module in ipairs({ "src/lexer/lexer.lua", "src/parser/parser.lua",
                          "src/optimizer/optimizer.lua", "src/codegen/lua54.lua" }) do
    test("self-compile " .. module, function()
        local chunk = compile(read_file(module), 2)
        local fn = assert(load(chunk, "=" .. module, "b"))
        assert(type(fn()) == "table")
    end)
end

test("self-compiled compiler produces identical output", function()
    local function load_compiled(path)
        return assert(load(compile(read_file(path), 2), "=" .. path, "b"))()
    end
    local L, P, C = load_compiled("src/lexer/lexer.lua"), load_compiled("src/parser/parser.lua"),
        load_compiled("src/codegen/lua54.lua")
    for _, name in ipairs(names) do
        local src = PROGRAMS[name]
        local a = C.compile(P.new(L.new(src):tokenize()):parse(), { chunkname = "=test" })
        local b = compile(src, 0)
        assert(a == b, "different bytecode for " .. name)
    end
end)

print(("\n%d passed, %d failed"):format(passed, failed))
if failed > 0 then os.exit(1) end
