-- Instruction listing for LuaForge (-S option)
-- Disassembles the prototypes produced by the Lua 5.4 generator into a
-- readable text similar to `luac -l -l`.

local Lua54 = require("src.codegen.lua54")

local Listing = {}

local OPNAMES, OPMODE = Lua54.OPNAMES, Lua54.OPMODE

local function decode(ins)
    local op = ins & 0x7f
    local mode = OPMODE[op]
    local a = (ins >> 7) & 0xff
    if mode == "iABC" then
        local k = (ins >> 15) & 1
        local b = (ins >> 16) & 0xff
        local c = (ins >> 24) & 0xff
        return op, ("%d %d %d%s"):format(a, b, c, k == 1 and " k" or "")
    elseif mode == "iABx" then
        return op, ("%d %d"):format(a, ins >> 15)
    elseif mode == "iAsBx" then
        return op, ("%d %d"):format(a, (ins >> 15) - Lua54.OFFSET_sBx)
    elseif mode == "isJ" then
        return op, ("%d"):format((ins >> 7) - Lua54.OFFSET_sJ)
    else
        return op, ("%d"):format(ins >> 7)
    end
end

local function constant_text(v)
    if type(v) == "string" then
        return ("%q"):format(v)
    end
    return tostring(v)
end

local function list_function(fs, out, name)
    out[#out + 1] = ("%s <%s:%d,%d> (%d instructions)"):format(
        fs.parent and "function" or "main", name, fs.linedefined, fs.lastlinedefined, #fs.code)
    out[#out + 1] = ("%d%s params, %d slots, %d upvalues, %d locals, %d constants, %d functions"):format(
        fs.numparams, fs.is_vararg and "+" or "", fs.maxstack, #fs.upvals, #fs.locvars, #fs.k, #fs.protos)

    for pc, ins in ipairs(fs.code) do
        local op, args = decode(ins)
        out[#out + 1] = ("\t%d\t[%s]\t%-10s\t%s"):format(pc, tostring(fs.lines[pc] or "-"), OPNAMES[op + 1], args)
    end

    out[#out + 1] = ("constants (%d):"):format(#fs.k)
    for i, v in ipairs(fs.k) do
        out[#out + 1] = ("\t%d\t%s"):format(i - 1, constant_text(v))
    end
    out[#out + 1] = ("locals (%d):"):format(#fs.locvars)
    for i, lv in ipairs(fs.locvars) do
        out[#out + 1] = ("\t%d\t%s\t%d\t%d"):format(i - 1, lv.name, lv.startpc + 1, lv.endpc + 1)
    end
    out[#out + 1] = ("upvalues (%d):"):format(#fs.upvals)
    for i, u in ipairs(fs.upvals) do
        out[#out + 1] = ("\t%d\t%s\t%d\t%d"):format(i - 1, u.name, u.instack, u.idx)
    end
    out[#out + 1] = ""

    for _, p in ipairs(fs.protos) do
        list_function(p, out, name)
    end
end

-- Returns the listing of an AST compiled with the Lua 5.4 generator
function Listing.generate(ast, chunkname)
    local main = Lua54.compile_tree(ast)
    local out = {}
    list_function(main, out, chunkname or "?")
    return table.concat(out, "\n")
end

return Listing
