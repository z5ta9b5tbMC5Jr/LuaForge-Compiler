-- Executes LuaForge-generated Lua 5.4 bytecode and compares its output with
-- running the original source in the host Lua 5.4 interpreter.
-- Usage (from the repository root): lua tests/bytecode_tests.lua

package.path = "./?.lua;" .. package.path

local Lexer = require("src.lexer.lexer")
local Parser = require("src.parser.parser")
local Optimizer = require("src.optimizer.optimizer")
local Lua54 = require("src.codegen.lua54")

local M = {}

function M.compile(source, level, debug_info)
    local ast = Parser.new(Lexer.new(source):tokenize()):parse()
    if level and level > 0 then
        local opt = Optimizer.new()
        ast = opt:constant_folding(ast)
        ast = opt:dead_code_elimination(ast)
        if level >= 2 then ast = opt:peephole_optimization(ast) end
    end
    return Lua54.compile(ast, { chunkname = "=test", debug_info = debug_info })
end

-- Runs a chunk with a private environment and returns its printed output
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
    if not ok then return nil, "runtime error: " .. tostring(rerr) end
    return table.concat(lines, "\n")
end

function M.check(source, level, debug_info)
    local expected, eerr = run(source, "t")
    assert(expected, "reference run failed: " .. tostring(eerr))
    local bytecode = M.compile(source, level, debug_info)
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

local PROGRAMS = {
    arithmetic = [[
        local a, b = 7, 2
        print(a + b, a - b, a * b, a / b, a % b, a ^ b, -a)
        print(1.5 + 2, 10 // 1 == 10, 3 % -2, 2^0.5 > 1.41)
        print("x" .. 1 .. "y" .. 2.5, #"hello")
    ]],
    comparisons = [[
        local a, b = 3, 5
        print(a < b, a > b, a <= 3, b >= 6, a == 3, a ~= 3)
        print(a and b, nil and 1, false or "d", a or b, not a, not nil)
    ]],
    control_flow = [[
        local n = 0
        for i = 1, 10 do
            if i % 2 == 0 then n = n + i elseif i == 5 then n = n + 100 else n = n - 1 end
        end
        print(n)
        for i = 10, 1, -3 do print("down", i) end
        local w = 0
        while true do
            w = w + 1
            if w > 4 then break end
        end
        print("w", w)
        for i = 1, 3 do
            for j = 1, 3 do
                if j == 2 then break end
                print(i, j)
            end
        end
    ]],
    functions = [[
        local function fact(n) if n <= 1 then return 1 end return n * fact(n - 1) end
        function fib(n) if n < 2 then return n end return fib(n - 1) + fib(n - 2) end
        local function pair(a, b) return b, a end
        local x, y = pair(1, 2)
        print(fact(10), fib(15), x, y)
        print(pair(3, 4))
        local function none() end
        local p, q = none()
        print(p, q)
        print(select("#", pair(pair(5, 6))))
    ]],
    closures = [[
        local function counter()
            local c = 0
            function inc() c = c + 1 return c end
            return inc
        end
        local f = counter()
        f() f()
        print(f())
        local fns = {}
        for i = 1, 3 do
            local function get() return i * 10 end
            fns[i] = get
        end
        print(fns[1](), fns[2](), fns[3]())
        local k = 1
        while k <= 2 do
            local v = k
            local function g() return v end
            fns[k] = g
            k = k + 1
        end
        print(fns[1](), fns[2]())
    ]],
    tables = [[
        local t = { 10, 20, 30, name = "lua", ["key"] = 5 }
        t.extra = t[1] + t[2]
        t[4] = #t
        print(t[1], t[3], t[4], t.name, t.key, t.extra, #t)
        local m = { {1, 2}, {3, 4} }
        print(m[2][1] + m[1][2])
        local function three() return 1, 2, 3 end
        local packed = { three() }
        print(#packed, packed[3])
        local big = {}
        for i = 1, 300 do big[i] = i end
        local lit = { 1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,
                      31,32,33,34,35,36,37,38,39,40,41,42,43,44,45,46,47,48,49,50,51,52,53,54,55 }
        print(#big, #lit, lit[55])
    ]],
    -- Optimizations must not change results
    optimizer_safety = [[
        local s = "5"
        print(s + 0, s * 1, math.type(s + 0))
        print(5 and true, nil or false, false and nil, true or nil)
        local inf = math.huge
        print(inf * 0 ~= inf * 0, 7 // 2, 7.0 // 2, -0.0)
        local calls = 0
        local function f() calls = calls + 1 return 1 end
        local r = f() * 0
        local z = f() and false
        print(calls, r, z, 1 == 1.0, "a" < "b", 2^53 + 1)
        print(pcall(function_does_not_exist))
    ]],
    globals_and_strings = [[
        greeting = "Hello"
        local name = "LuaForge"
        print(greeting .. ", " .. name .. "!", string.upper(name), string.rep("ab", 3))
        print(math.max(3, 9, 4), tostring(nil), type(print))
        print("tab\tnew\\line")
    ]],
}

if ... == nil or ... ~= "module" then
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
            test(("%s -O %d"):format(name, level), function() M.check(PROGRAMS[name], level) end)
        end
        test(name .. " -g", function() M.check(PROGRAMS[name], 0, true) end)
    end

    for _, example in ipairs({ "simple", "optimization_test", "advanced" }) do
        for level = 0, 2 do
            test(("examples/%s.lua -O %d"):format(example, level), function()
                M.check(read_file("examples/" .. example .. ".lua"), level)
            end)
        end
    end

    print(("\n%d passed, %d failed"):format(passed, failed))
    if failed > 0 then os.exit(1) end
end

return M
