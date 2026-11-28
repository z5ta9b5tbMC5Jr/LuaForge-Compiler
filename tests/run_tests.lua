-- LuaForge test runner
-- Usage (from the repository root): lua tests/run_tests.lua

package.path = "./?.lua;" .. package.path

local Lexer = require("src.lexer.lexer")
local Parser = require("src.parser.parser")
local Optimizer = require("src.optimizer.optimizer")
local Listing = require("src.codegen.codegen")

local function compile(source, level)
    local ast = Parser.new(Lexer.new(source):tokenize()):parse()
    if level and level > 0 then
        local opt = Optimizer.new()
        ast = opt:constant_folding(ast)
        ast = opt:dead_code_elimination(ast)
        if level >= 2 then
            ast = opt:peephole_optimization(ast)
        end
    end
    return Listing.generate(ast), ast
end

local function read_file(path)
    local f = assert(io.open(path, "r"))
    local s = f:read("*a")
    f:close()
    return s
end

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

-- Every example must compile at every optimization level
for _, example in ipairs({ "simple", "optimization_test", "advanced" }) do
    for level = 0, 2 do
        test(("examples/%s.lua -O %d"):format(example, level), function()
            compile(read_file("examples/" .. example .. ".lua"), level)
        end)
    end
end

test("constant folding: 5 + 3 becomes 8", function()
    local _, ast = compile("local x = 5 + 3", 1)
    local init = ast.body[1].inits[1]
    assert(init.type == "Literal" and init.value == 8, "expected literal 8")
end)

test("dead code: if false is removed", function()
    local _, ast = compile("if false then print(1) end", 1)
    assert(#ast.body == 0, "expected empty program")
end)

test("precedence: 1 + 2 * 3 folds to 7", function()
    local _, ast = compile("local x = 1 + 2 * 3", 1)
    assert(ast.body[1].inits[1].value == 7)
end)

test("right associativity: 2 ^ 3 ^ 2 folds to 512", function()
    local _, ast = compile("local x = 2 ^ 3 ^ 2", 1)
    assert(ast.body[1].inits[1].value == 512)
end)

test("parses elseif, break, tables, indexing and multiple returns", function()
    compile([[
        local function f(a, b) return a, b end
        local q, r = f(1, 2)
        local t = { 1, 2, x = 3, ["y"] = 4 }
        t.z = t[1] + #t
        while true do
            if q > 1 then break elseif q < 0 then q = 0 else q = q + 1 end
        end
    ]], 2)
end)

test("dead code: if true keeps locals scoped", function()
    local _, ast = compile("if true then local x = 1 end", 1)
    assert(ast.body[1].type == "DoStatement", "expected a do block")
end)

test("listing shows Lua 5.4 opcodes", function()
    local listing = compile("local t = {} t:m(1)")
    assert(listing:find("SELF") and listing:find("NEWTABLE") and listing:find("CALL"))
end)

test("syntax error is reported", function()
    local ok = pcall(compile, "local x = ")
    assert(not ok, "expected an error")
end)

print(("\n%d passed, %d failed"):format(passed, failed))
if failed > 0 then os.exit(1) end
