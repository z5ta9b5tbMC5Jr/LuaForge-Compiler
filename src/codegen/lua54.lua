-- LuaForge Lua 5.4 bytecode generator
-- Compiles the LuaForge AST into a real Lua 5.4 binary chunk that can be
-- executed by the standard `lua` 5.4 interpreter (lua file.luac) or loaded
-- with load(chunk, name, "b").
--
-- The generator follows the conventions of the reference compiler (lparser.c /
-- lcode.c) in a simplified form: every expression is materialized into a
-- register and locals live in consecutive registers.

local Lua54 = {}

---------------------------------------------------------------------------
-- Opcodes (lopcodes.h, Lua 5.4)
---------------------------------------------------------------------------
local OPNAMES = {
    "MOVE", "LOADI", "LOADF", "LOADK", "LOADKX", "LOADFALSE", "LFALSESKIP",
    "LOADTRUE", "LOADNIL", "GETUPVAL", "SETUPVAL", "GETTABUP", "GETTABLE",
    "GETI", "GETFIELD", "SETTABUP", "SETTABLE", "SETI", "SETFIELD", "NEWTABLE",
    "SELF", "ADDI", "ADDK", "SUBK", "MULK", "MODK", "POWK", "DIVK", "IDIVK",
    "BANDK", "BORK", "BXORK", "SHRI", "SHLI", "ADD", "SUB", "MUL", "MOD", "POW",
    "DIV", "IDIV", "BAND", "BOR", "BXOR", "SHL", "SHR", "MMBIN", "MMBINI",
    "MMBINK", "UNM", "BNOT", "NOT", "LEN", "CONCAT", "CLOSE", "TBC", "JMP", "EQ",
    "LT", "LE", "EQK", "EQI", "LTI", "LEI", "GTI", "GEI", "TEST", "TESTSET",
    "CALL", "TAILCALL", "RETURN", "RETURN0", "RETURN1", "FORLOOP", "FORPREP",
    "TFORPREP", "TFORCALL", "TFORLOOP", "SETLIST", "CLOSURE", "VARARG",
    "VARARGPREP", "EXTRAARG"
}
local OP = {}
for i, name in ipairs(OPNAMES) do OP[name] = i - 1 end
Lua54.OP = OP
Lua54.OPNAMES = OPNAMES

-- Instruction formats, used by the disassembler
Lua54.OPMODE = {}
for i = 0, #OPNAMES - 1 do Lua54.OPMODE[i] = "iABC" end
for _, name in ipairs({ "LOADK", "LOADKX", "FORLOOP", "FORPREP", "TFORPREP", "TFORLOOP", "CLOSURE" }) do
    Lua54.OPMODE[OP[name]] = "iABx"
end
Lua54.OPMODE[OP.LOADI] = "iAsBx"
Lua54.OPMODE[OP.LOADF] = "iAsBx"
Lua54.OPMODE[OP.JMP] = "isJ"
Lua54.OPMODE[OP.EXTRAARG] = "iAx"

-- Metamethod events used by OP_MMBIN (ltm.h)
local TM = {
    ADD = 6, SUB = 7, MUL = 8, MOD = 9, POW = 10, DIV = 11, IDIV = 12,
    BAND = 13, BOR = 14, BXOR = 15, SHL = 16, SHR = 17,
}

local MAXARG_A = 255
local MAXARG_C = 255
local MAXARG_Bx = (1 << 17) - 1
local OFFSET_sBx = MAXARG_Bx >> 1
local OFFSET_sJ = ((1 << 25) - 1) >> 1
local MAXREGS = 255
local LFIELDS_PER_FLUSH = 50
local MAXSHORTLEN = 40
local LIMLINEDIFF = 0x80
local MAXIWTHABS = 128

Lua54.OFFSET_sBx = OFFSET_sBx
Lua54.OFFSET_sJ = OFFSET_sJ

local function iABC(op, a, b, c, k)
    if a < 0 or a > MAXARG_A or b < 0 or b > 255 or c < 0 or c > MAXARG_C then
        error("instruction argument out of range (" .. OPNAMES[op + 1] .. ")", 0)
    end
    return op | (a << 7) | ((k or 0) << 15) | (b << 16) | (c << 24)
end

local function iABx(op, a, bx)
    if bx < 0 or bx > MAXARG_Bx then
        error("control structure too long", 0)
    end
    return op | (a << 7) | (bx << 15)
end

local function iAsBx(op, a, sbx)
    return iABx(op, a, sbx + OFFSET_sBx)
end

local function isJ(op, sj)
    return op | ((sj + OFFSET_sJ) << 7)
end

local function iAx(op, ax)
    return op | (ax << 7)
end

local function is_multi(e)
    return e and (e.type == "FunctionCall" or e.type == "MethodCall" or e.type == "Vararg")
end

---------------------------------------------------------------------------
-- Function state
---------------------------------------------------------------------------
local Gen = {}
Gen.__index = Gen

local function new_fs(parent, linedefined, lastlinedefined)
    return {
        parent = parent,
        code = {},
        lines = {},       -- source line of each instruction
        lineinfo = {},    -- encoded relative line info
        abslineinfo = {}, -- { pc, line }
        previousline = linedefined or 0,
        iwthabs = 0,
        linedefined = linedefined or 0,
        lastlinedefined = lastlinedefined or 0,
        k = {},
        kmap = {},
        protos = {},
        upvals = {},      -- { name, instack, idx, attrib }
        actvars = {},     -- active locals: { name, reg, block, attrib }
        locvars = {},     -- debug info: { name, startpc, endpc }
        pending_gotos = {},
        freereg = 0,
        maxstack = 2,
        block = nil,
        needclose = false,
        numparams = 0,
        is_vararg = false,
    }
end

function Gen:error(message, line)
    error(("%s at line %d"):format(message, line or self.line or 0), 0)
end

function Gen:emit(ins)
    local fs = self.fs
    table.insert(fs.code, ins)
    local pc = #fs.code - 1
    local line = self.line or fs.previousline

    -- Line information, as savelineinfo in lcode.c
    local linedif = line - fs.previousline
    local iwthabs = fs.iwthabs
    fs.iwthabs = iwthabs + 1
    if math.abs(linedif) >= LIMLINEDIFF or iwthabs >= MAXIWTHABS then
        table.insert(fs.abslineinfo, { pc = pc, line = line })
        linedif = -LIMLINEDIFF
        fs.iwthabs = 1
    end
    fs.lineinfo[pc + 1] = linedif
    fs.lines[pc + 1] = line
    fs.previousline = line
    return pc
end

function Gen:set_line(node)
    if node and node.line and node.line > 0 then
        self.line = node.line
    end
end

function Gen:pc()
    return #self.fs.code
end

function Gen:jump()
    return self:emit(isJ(OP.JMP, 0))
end

function Gen:patch(jpc, dest)
    self.fs.code[jpc + 1] = isJ(OP.JMP, dest - (jpc + 1))
end

function Gen:set_free(n)
    local fs = self.fs
    fs.freereg = n
    self:check_stack(n)
end

function Gen:check_stack(n)
    local fs = self.fs
    if n > fs.maxstack then
        if n > MAXREGS then
            self:error("function or expression needs too many registers")
        end
        fs.maxstack = n
    end
end

function Gen:reserve(n)
    local r = self.fs.freereg
    self:set_free(r + (n or 1))
    return r
end

function Gen:nvarstack()
    return #self.fs.actvars
end

function Gen:add_k(v)
    local fs = self.fs
    local key
    if type(v) == "string" then
        key = "s" .. v
    elseif math.type(v) == "integer" then
        key = "i" .. v
    else
        key = "f" .. string.pack("=n", v)
    end
    local idx = fs.kmap[key]
    if idx then return idx end
    table.insert(fs.k, v)
    idx = #fs.k - 1
    fs.kmap[key] = idx
    return idx
end

---------------------------------------------------------------------------
-- Blocks, variables and labels
---------------------------------------------------------------------------
function Gen:enter_block(isloop)
    local fs = self.fs
    fs.block = {
        prev = fs.block,
        nactvar = #fs.actvars,
        upval = false,
        isloop = isloop,
        breaks = {},
        labels = {},
    }
    return fs.block
end

function Gen:leave_block()
    local fs = self.fs
    local bl = fs.block
    -- Captured locals must be closed before their registers are reused
    if bl.upval and bl.prev then
        self:emit(iABC(OP.CLOSE, bl.nactvar, 0, 0))
    end
    for _ = #fs.actvars, bl.nactvar + 1, -1 do
        local v = table.remove(fs.actvars)
        v.debug.endpc = self:pc()
    end

    -- Pending gotos of this block now belong to the enclosing block
    for _, g in ipairs(fs.pending_gotos) do
        if g.block == bl then
            g.block = bl.prev
            if g.nactvar > bl.nactvar then g.nactvar = bl.nactvar end
        end
    end
    if not bl.prev and #fs.pending_gotos > 0 then
        local g = fs.pending_gotos[1]
        self:error(("no visible label '%s' for goto"):format(g.name), g.line)
    end

    fs.block = bl.prev
    self:set_free(#fs.actvars)
    return bl
end

function Gen:add_local(name, reg, attrib)
    local fs = self.fs
    local v = { name = name, reg = reg, block = fs.block, attrib = attrib or "" }
    v.debug = { name = name, startpc = self:pc(), endpc = 0 }
    table.insert(fs.locvars, v.debug)
    table.insert(fs.actvars, v)
    return v
end

local function find_local(fs, name)
    for i = #fs.actvars, 1, -1 do
        if fs.actvars[i].name == name then return fs.actvars[i] end
    end
end

local function find_upval(fs, name)
    for i, u in ipairs(fs.upvals) do
        if u.name == name then return i - 1, u end
    end
end

-- Returns kind, index, info where kind is "local", "upval" or "global"
local function resolve(fs, name)
    local v = find_local(fs, name)
    if v then return "local", v.reg, v end
    local u, info = find_upval(fs, name)
    if u then return "upval", u, info end
    if not fs.parent then return "global" end

    local kind, idx, var = resolve(fs.parent, name)
    if kind == "global" then return "global" end
    local entry
    if kind == "local" then
        var.block.upval = true
        fs.parent.needclose = true
        entry = { name = name, instack = 1, idx = idx, attrib = var.attrib }
    else
        entry = { name = name, instack = 0, idx = idx, attrib = var.attrib }
    end
    table.insert(fs.upvals, entry)
    return "upval", #fs.upvals - 1, entry
end

function Gen:env()
    local kind, idx = resolve(self.fs, "_ENV")
    if kind == "local" then return nil, idx end
    return idx
end

---------------------------------------------------------------------------
-- Expressions
---------------------------------------------------------------------------
local ARITH = {
    ["+"] = { OP.ADD, TM.ADD }, ["-"] = { OP.SUB, TM.SUB },
    ["*"] = { OP.MUL, TM.MUL }, ["%"] = { OP.MOD, TM.MOD },
    ["^"] = { OP.POW, TM.POW }, ["/"] = { OP.DIV, TM.DIV },
    ["//"] = { OP.IDIV, TM.IDIV },
    ["&"] = { OP.BAND, TM.BAND }, ["|"] = { OP.BOR, TM.BOR },
    ["~"] = { OP.BXOR, TM.BXOR }, ["<<"] = { OP.SHL, TM.SHL },
    [">>"] = { OP.SHR, TM.SHR },
}

-- { opcode, swap operands, k }
local COMPARE = {
    ["=="] = { OP.EQ, false, 1 }, ["~="] = { OP.EQ, false, 0 },
    ["<"] = { OP.LT, false, 1 }, [">"] = { OP.LT, true, 1 },
    ["<="] = { OP.LE, false, 1 }, [">="] = { OP.LE, true, 1 },
}

local UNARY = { ["-"] = OP.UNM, ["not"] = OP.NOT, ["#"] = OP.LEN, ["~"] = OP.BNOT }

function Gen:load_k(r, kidx)
    if kidx <= MAXARG_Bx then
        self:emit(iABx(OP.LOADK, r, kidx))
    else
        self:emit(iABx(OP.LOADKX, r, 0))
        self:emit(iAx(OP.EXTRAARG, kidx))
    end
end

function Gen:load_literal(v, r)
    if v == nil then
        self:emit(iABC(OP.LOADNIL, r, 0, 0))
    elseif v == true then
        self:emit(iABC(OP.LOADTRUE, r, 0, 0))
    elseif v == false then
        self:emit(iABC(OP.LOADFALSE, r, 0, 0))
    elseif math.type(v) == "integer" and v >= -OFFSET_sBx and v <= OFFSET_sBx + 1 then
        self:emit(iAsBx(OP.LOADI, r, v))
    elseif math.type(v) == "float" and v == math.floor(v) and v >= -OFFSET_sBx and v <= OFFSET_sBx + 1
        and not (v == 0 and 1 / v < 0) then
        self:emit(iAsBx(OP.LOADF, r, math.tointeger(v)))
    else
        self:load_k(r, self:add_k(v))
    end
end

-- Loads the _ENV table into a register when it cannot be used as an upvalue
function Gen:env_table(r)
    local up, reg = self:env()
    if up then
        self:emit(iABC(OP.GETUPVAL, r, up, 0))
    elseif reg ~= r then
        self:emit(iABC(OP.MOVE, r, reg, 0))
    end
end

function Gen:global_get(name, r)
    local up = self:env()
    local k = self:add_k(name)
    if up and k <= MAXARG_C and #name <= MAXSHORTLEN then
        self:emit(iABC(OP.GETTABUP, r, up, k))
    else
        local save = self.fs.freereg
        self:env_table(r)
        local kr = self:reserve()
        self:load_k(kr, k)
        self:emit(iABC(OP.GETTABLE, r, r, kr))
        self:set_free(save)
    end
end

function Gen:global_set(name, vreg)
    local up = self:env()
    local k = self:add_k(name)
    if up and k <= 255 and #name <= MAXSHORTLEN then
        self:emit(iABC(OP.SETTABUP, up, k, vreg))
    else
        local save = self.fs.freereg
        local t = self:reserve()
        self:env_table(t)
        local kr = self:reserve()
        self:load_k(kr, k)
        self:emit(iABC(OP.SETTABLE, t, kr, vreg))
        self:set_free(save)
    end
end

-- Puts the value of `e` in a new register at the top of the stack
function Gen:expr_next(e)
    local r = self:reserve()
    self:expr_into(e, r)
    self:set_free(r + 1)
    return r
end

-- Returns a register holding `e` (a local's own register when possible)
function Gen:expr_any(e)
    if e.type == "Identifier" then
        local kind, reg = resolve(self.fs, e.name)
        if kind == "local" then return reg end
    end
    return self:expr_next(e)
end

-- Runs fn(base) with `base` at the top of the stack, so fn may use the
-- consecutive registers after it; the result ends up in r.
function Gen:at_top(r, fn)
    if r == self.fs.freereg - 1 then
        fn(r)
        self:set_free(r + 1)
    else
        local base = self:reserve()
        fn(base)
        self:emit(iABC(OP.MOVE, r, base, 0))
        self:set_free(base)
    end
end

-- Compiles a multi-value expression (call or '...') with its first value in
-- `base` (the top register). nresults = -1 keeps all values.
function Gen:multi(e, base, nresults)
    self:set_line(e)
    if e.type == "Vararg" then
        self:emit(iABC(OP.VARARG, base, 0, nresults + 1))
        self:set_free(base + 1)
    else
        self:call(e, base, nresults)
    end
end

-- Compiles `e` into the already reserved register r
function Gen:expr_into(e, r)
    local t = e.type
    local save = self.fs.freereg
    local line = e.line
    self:set_line(e)

    if t == "Literal" then
        self:load_literal(e.value, r)

    elseif t == "Identifier" then
        local kind, idx = resolve(self.fs, e.name)
        if kind == "local" then
            if idx ~= r then self:emit(iABC(OP.MOVE, r, idx, 0)) end
        elseif kind == "upval" then
            self:emit(iABC(OP.GETUPVAL, r, idx, 0))
        else
            self:global_get(e.name, r)
        end

    elseif t == "Paren" then
        self:expr_into(e.expression, r)

    elseif t == "Vararg" then
        self:emit(iABC(OP.VARARG, r, 0, 2))

    elseif t == "MemberExpression" then
        local o = self:expr_any(e.object)
        local k = self:expr_any(e.property)
        self:set_line(e)
        self:emit(iABC(OP.GETTABLE, r, o, k))

    elseif t == "UnaryExpression" then
        local op = UNARY[e.operator] or self:error("unknown unary operator " .. tostring(e.operator))
        local o = self:expr_any(e.operand)
        self:set_line(e)
        self:emit(iABC(op, r, o, 0))

    elseif t == "BinaryExpression" then
        local op = e.operator
        if ARITH[op] then
            local l = self:expr_any(e.left)
            local rr = self:expr_any(e.right)
            self.line = line
            self:emit(iABC(ARITH[op][1], r, l, rr))
            -- Fallback to metamethods; skipped by the VM when the fast path succeeds
            self:emit(iABC(OP.MMBIN, l, rr, ARITH[op][2]))
        elseif COMPARE[op] then
            local c = COMPARE[op]
            local l = self:expr_any(e.left)
            local rr = self:expr_any(e.right)
            if c[2] then l, rr = rr, l end
            self.line = line
            self:emit(iABC(c[1], l, rr, 0, c[3]))
            self:emit(isJ(OP.JMP, 1))
            self:emit(iABC(OP.LFALSESKIP, r, 0, 0))
            self:emit(iABC(OP.LOADTRUE, r, 0, 0))
        elseif op == "and" or op == "or" then
            self:expr_into(e.left, r)
            self:set_free(save)
            self:emit(iABC(OP.TEST, r, 0, 0, op == "and" and 0 or 1))
            local j = self:jump()
            self:expr_into(e.right, r)
            self:patch(j, self:pc())
        elseif op == ".." then
            -- a .. b .. c is a single CONCAT over consecutive registers
            local operands = { e.left }
            local rest = e.right
            while rest.type == "BinaryExpression" and rest.operator == ".." do
                table.insert(operands, rest.left)
                rest = rest.right
            end
            table.insert(operands, rest)
            self:at_top(r, function(base)
                self:expr_into(operands[1], base)
                self:set_free(base + 1)
                for i = 2, #operands do self:expr_next(operands[i]) end
                self.line = line
                self:emit(iABC(OP.CONCAT, base, #operands, 0))
            end)
        else
            self:error("unknown binary operator " .. tostring(op))
        end

    elseif t == "FunctionCall" or t == "MethodCall" then
        self:at_top(r, function(base) self:call(e, base, 1) end)

    elseif t == "FunctionExpression" then
        self:closure(e, r)

    elseif t == "TableLiteral" then
        self:at_top(r, function(base) self:table_constructor(e, base) end)

    else
        self:error("cannot compile expression of type " .. tostring(t))
    end

    self:set_free(save)
end

-- Compiles a call with the function in `base` (base must be the top register).
-- nresults = -1 means "all results" (multret).
function Gen:call(e, base, nresults)
    local line = e.line
    if e.type == "MethodCall" then
        -- SELF: R[base+1] := obj; R[base] := obj[method]
        self:expr_into(e.object, base)
        self:set_free(base + 2)
        local k = self:add_k(e.method)
        self:set_line(e)
        if k <= MAXARG_C then
            self:emit(iABC(OP.SELF, base, base, k, 1))
        else
            local kr = self:reserve()
            self:load_k(kr, k)
            self:emit(iABC(OP.SELF, base, base, kr, 0))
            self:set_free(base + 2)
        end
    else
        self:expr_into(e.callee, base)
        self:set_free(base + 1)
    end

    local args = e.arguments
    local multret = false
    for i, arg in ipairs(args) do
        if i == #args and is_multi(arg) then
            self:multi(arg, self:reserve(), -1)
            multret = true
        else
            self:expr_next(arg)
        end
    end

    local nargs = self.fs.freereg - base - 1
    self.line = line
    self:emit(iABC(OP.CALL, base, multret and 0 or (nargs + 1), nresults + 1))
    self:set_free(base + 1)
end

function Gen:set_list(base, count, stored)
    local c, extra = stored % (MAXARG_C + 1), stored // (MAXARG_C + 1)
    self:emit(iABC(OP.SETLIST, base, count, c, extra > 0 and 1 or 0))
    if extra > 0 then self:emit(iAx(OP.EXTRAARG, extra)) end
end

function Gen:table_constructor(e, base)
    -- Size hints are optional; the table grows as needed
    self:emit(iABC(OP.NEWTABLE, base, 0, 0))
    self:emit(iAx(OP.EXTRAARG, 0))
    self:set_free(base + 1)

    local items = e.items or {}
    local pending, stored = 0, 0
    for i, item in ipairs(items) do
        if item.key then
            local save = self.fs.freereg
            local k = self:expr_any(item.key)
            local v = self:expr_any(item.value)
            self:emit(iABC(OP.SETTABLE, base, k, v))
            self:set_free(save)
        elseif i == #items and is_multi(item.value) then
            self:multi(item.value, self:reserve(), -1)
            self:set_list(base, 0, stored)  -- B = 0: up to the stack top
            pending = 0
        else
            self:expr_next(item.value)
            pending = pending + 1
            if pending == LFIELDS_PER_FLUSH then
                self:set_list(base, pending, stored)
                stored = stored + pending
                pending = 0
                self:set_free(base + 1)
            end
        end
    end
    if pending > 0 then
        self:set_list(base, pending, stored)
    end
    self:set_free(base + 1)
end

-- Evaluates `exps` into `nvars` consecutive registers starting at the top
function Gen:adjust_assign(nvars, exps)
    local base = self.fs.freereg
    local nexps = #exps
    for i, e in ipairs(exps) do
        if i == nexps and is_multi(e) then
            local extra = math.max(nvars - nexps + 1, 0)
            local r = self:reserve()
            self:multi(e, r, extra)
            self:set_free(r + extra)
        else
            self:expr_next(e)
        end
    end
    if nexps < nvars and not is_multi(exps[nexps]) then
        local first = self.fs.freereg
        local count = nvars - nexps
        self:reserve(count)
        self:emit(iABC(OP.LOADNIL, first, count - 1, 0))
    end
    self:set_free(base + nvars)
end

---------------------------------------------------------------------------
-- Statements
---------------------------------------------------------------------------
function Gen:block(stmts)
    for _, s in ipairs(stmts) do
        self:statement(s)
        self:set_free(self:nvarstack())
    end
end

function Gen:check_assignable(name, kind, info)
    if (kind == "local" or kind == "upval") and info and info.attrib ~= "" then
        self:error(("attempt to assign to const variable '%s'"):format(name))
    end
end

function Gen:store_var(name, vreg)
    local kind, idx, info = resolve(self.fs, name)
    self:check_assignable(name, kind, info)
    if kind == "local" then
        if idx ~= vreg then self:emit(iABC(OP.MOVE, idx, vreg, 0)) end
    elseif kind == "upval" then
        self:emit(iABC(OP.SETUPVAL, vreg, idx, 0))
    else
        self:global_set(name, vreg)
    end
end

function Gen:cond_jump_if_false(cond)
    local r = self:expr_any(cond)
    self:emit(iABC(OP.TEST, r, 0, 0, 0))
    local j = self:jump()
    self:set_free(self:nvarstack())
    return j
end

function Gen:assignment(s)
    local targets, values = s.targets, s.values

    -- Single target: no conflicts are possible
    if #targets == 1 and #values == 1 then
        local target = targets[1]
        if target.type == "Identifier" then
            local v = self:expr_next(values[1])
            self:set_line(s)
            self:store_var(target.name, v)
        else
            local o = self:expr_any(target.object)
            local k = self:expr_any(target.property)
            local v = self:expr_any(values[1])
            self:set_line(target)
            self:emit(iABC(OP.SETTABLE, o, k, v))
        end
        return
    end

    -- Multiple assignment: evaluate table/key operands into fresh registers,
    -- then all values, then store them (right to left, as Lua does)
    local slots = {}
    for i, target in ipairs(targets) do
        if target.type == "MemberExpression" then
            slots[i] = { o = self:expr_next(target.object), k = self:expr_next(target.property), node = target }
        else
            local kind, _, info = resolve(self.fs, target.name)
            self:check_assignable(target.name, kind, info)
            slots[i] = { name = target.name }
        end
    end
    local vbase = self.fs.freereg
    self:adjust_assign(#targets, values)
    self:set_line(s)
    for i = #targets, 1, -1 do
        local slot, v = slots[i], vbase + i - 1
        if slot.name then
            self:store_var(slot.name, v)
        else
            self:emit(iABC(OP.SETTABLE, slot.o, slot.k, v))
        end
    end
end

-- Generic for: for names in exprs do body end
function Gen:for_in(s)
    self:enter_block(true)
    local base = self.fs.freereg
    self:adjust_assign(4, s.exprs)   -- iterator, state, control, closing value
    for _ = 1, 4 do self:add_local("(for state)", nil) end
    for i = 1, 4 do self.fs.actvars[#self.fs.actvars - 4 + i].reg = base + i - 1 end
    -- The closing value is a to-be-closed variable
    self.fs.block.upval = true
    self.fs.needclose = true
    self:check_stack(base + 4 + 3)   -- room for the iterator call

    local prep = self:emit(iABx(OP.TFORPREP, base, 0))
    self:enter_block(false)
    local nvars = #s.names
    local vbase = self:reserve(nvars)
    for i, name in ipairs(s.names) do self:add_local(name, vbase + i - 1) end
    self:block(s.body)
    self:leave_block()

    self:set_line(s)
    local call_pc = self:pc()
    self.fs.code[prep + 1] = iABx(OP.TFORPREP, base, call_pc - (prep + 1))
    self:emit(iABC(OP.TFORCALL, base, 0, nvars))
    local loop = self:emit(iABx(OP.TFORLOOP, base, 0))
    self.fs.code[loop + 1] = iABx(OP.TFORLOOP, base, (loop + 1) - (prep + 1))

    local bl = self:leave_block()
    for _, j in ipairs(bl.breaks) do self:patch(j, self:pc()) end
end

function Gen:find_label(name)
    local bl = self.fs.block
    while bl do
        for _, l in ipairs(bl.labels) do
            if l.name == name then return l end
        end
        bl = bl.prev
    end
end

function Gen:label(s)
    local fs = self.fs
    if self:find_label(s.name) then
        self:error(("label '%s' already defined"):format(s.name), s.line)
    end
    local bl = fs.block
    local label = {
        name = s.name,
        pc = self:pc(),
        -- A label at the end of a block is outside the scope of its locals
        nactvar = s.at_end and bl.nactvar or #fs.actvars,
    }
    table.insert(bl.labels, label)

    -- Resolve pending forward gotos that can see this label
    local remaining = {}
    for _, g in ipairs(fs.pending_gotos) do
        if g.name == s.name and g.block == bl then
            if g.nactvar < label.nactvar then
                local var = fs.actvars[g.nactvar + 1]
                self:error(("<goto %s> at line %d jumps into the scope of local '%s'")
                    :format(g.name, g.line, var and var.name or "?"), g.line)
            end
            if g.level > label.nactvar then
                fs.code[g.slot + 1] = iABC(OP.CLOSE, label.nactvar, 0, 0)
            end
            self:patch(g.jump, label.pc)
        else
            table.insert(remaining, g)
        end
    end
    fs.pending_gotos = remaining
end

function Gen:goto_statement(s)
    local fs = self.fs
    local level = #fs.actvars
    local label = self:find_label(s.label)
    if label then
        -- Backward jump
        if level > label.nactvar then
            self:emit(iABC(OP.CLOSE, label.nactvar, 0, 0))
        end
        self:patch(self:jump(), label.pc)
    else
        -- Forward jump: the first slot becomes a CLOSE when needed (else a no-op jump)
        local slot = self:emit(isJ(OP.JMP, 0))
        local j = self:jump()
        table.insert(fs.pending_gotos, {
            name = s.label, slot = slot, jump = j, nactvar = level, level = level,
            block = fs.block, line = s.line
        })
    end
end

function Gen:statement(s)
    local t = s.type
    self:set_line(s)

    if t == "VariableDeclaration" then
        local base = self.fs.freereg
        local attribs = s.attribs or {}
        self:adjust_assign(#s.names, s.inits or {})
        local toclose = nil
        for i, name in ipairs(s.names) do
            local attrib = attribs[i] or ""
            self:add_local(name, base + i - 1, attrib)
            if attrib == "close" then
                if toclose then
                    self:error("multiple to-be-closed variables in local list")
                end
                toclose = base + i - 1
            end
        end
        if toclose then
            self.fs.block.upval = true
            self.fs.needclose = true
            self:emit(iABC(OP.TBC, toclose, 0, 0))
        end

    elseif t == "LocalFunction" then
        local reg = self:reserve()
        self:add_local(s.name, reg)  -- visible inside its own body (recursion)
        self:closure(s.func, reg)

    elseif t == "Assignment" then
        self:assignment(s)

    elseif t == "ExpressionStatement" then
        local e = s.expression
        if e.type ~= "FunctionCall" and e.type ~= "MethodCall" then
            self:error("only function calls can be used as statements")
        end
        self:call(e, self:reserve(), 0)

    elseif t == "IfStatement" then
        local jfalse = self:cond_jump_if_false(s.condition)
        self:enter_block(false)
        self:block(s.consequent)
        self:leave_block()
        if s.alternate and #s.alternate > 0 then
            local jend = self:jump()
            self:patch(jfalse, self:pc())
            self:enter_block(false)
            self:block(s.alternate)
            self:leave_block()
            self:patch(jend, self:pc())
        else
            self:patch(jfalse, self:pc())
        end

    elseif t == "WhileStatement" then
        local start = self:pc()
        local jexit = self:cond_jump_if_false(s.condition)
        self:enter_block(true)
        self:block(s.body)
        local bl = self:leave_block()
        self:patch(self:jump(), start)
        local exit = self:pc()
        self:patch(jexit, exit)
        for _, j in ipairs(bl.breaks) do self:patch(j, exit) end

    elseif t == "RepeatStatement" then
        local start = self:pc()
        self:enter_block(true)          -- loop block (break target)
        local scope = self:enter_block(false)  -- body scope, visible in 'until'
        self:block(s.body)
        self:set_line(s.condition)
        local r = self:expr_any(s.condition)
        if scope.upval then
            -- Repeating must close the upvalues of this iteration first
            self:emit(iABC(OP.TEST, r, 0, 0, 1))
            local jexit = self:jump()
            self:emit(iABC(OP.CLOSE, scope.nactvar, 0, 0))
            self:patch(self:jump(), start)
            self:patch(jexit, self:pc())
        else
            self:emit(iABC(OP.TEST, r, 0, 0, 0))
            self:patch(self:jump(), start)
        end
        self:leave_block()
        local bl = self:leave_block()
        for _, j in ipairs(bl.breaks) do self:patch(j, self:pc()) end

    elseif t == "DoStatement" then
        self:enter_block(false)
        self:block(s.body)
        self:leave_block()

    elseif t == "ForStatement" then
        self:enter_block(true)
        local base = self.fs.freereg
        self:expr_next(s.start)
        self:expr_next(s.stop)
        if s.step then
            self:expr_next(s.step)
        else
            self:load_literal(1, self:reserve())
        end
        self:add_local("(for state)", base)
        self:add_local("(for state)", base + 1)
        self:add_local("(for state)", base + 2)

        self:set_line(s)
        local prep = self:emit(iABx(OP.FORPREP, base, 0))
        self:enter_block(false)
        self:add_local(s.variable, self:reserve())
        self:block(s.body)
        self:leave_block()

        self:set_line(s)
        local loop = self:pc()
        self.fs.code[prep + 1] = iABx(OP.FORPREP, base, loop - (prep + 1))
        self:emit(iABx(OP.FORLOOP, base, (loop + 1) - (prep + 1)))

        local bl = self:leave_block()
        for _, j in ipairs(bl.breaks) do self:patch(j, self:pc()) end

    elseif t == "ForInStatement" then
        self:for_in(s)

    elseif t == "ReturnStatement" then
        local values = s.values or {}
        local n = #values
        if n == 0 then
            self:emit(iABC(OP.RETURN, self:nvarstack(), 1, 0))
        elseif n == 1 and not is_multi(values[1]) then
            local r = self:expr_any(values[1])
            self:set_line(s)
            self:emit(iABC(OP.RETURN, r, 2, 0))
        else
            local base = self.fs.freereg
            local multret = false
            for i, v in ipairs(values) do
                if i == n and is_multi(v) then
                    self:multi(v, self:reserve(), -1)
                    multret = true
                else
                    self:expr_next(v)
                end
            end
            self:set_line(s)
            self:emit(iABC(OP.RETURN, base, multret and 0 or n + 1, 0))
        end

    elseif t == "BreakStatement" then
        local bl = self.fs.block
        while bl and not bl.isloop do bl = bl.prev end
        if not bl then self:error("break outside a loop") end
        -- Close upvalues of locals declared inside the loop (harmless if none)
        if self:nvarstack() > bl.nactvar then
            self:emit(iABC(OP.CLOSE, bl.nactvar, 0, 0))
        end
        table.insert(bl.breaks, self:jump())

    elseif t == "GotoStatement" then
        self:goto_statement(s)

    elseif t == "LabelStatement" then
        self:label(s)

    elseif t == "Program" then
        -- Produced by the optimizer when removing statements
        self:block(s.body)

    else
        self:error("cannot compile statement of type " .. tostring(t))
    end
end

-- Final fixes, as luaK_finish does
function Gen:finish()
    local fs = self.fs
    for i, ins in ipairs(fs.code) do
        if (ins & 0x7f) == OP.RETURN then
            if fs.needclose then ins = ins | (1 << 15) end
            if fs.is_vararg then
                ins = (ins & ~(0xff << 24)) | ((fs.numparams + 1) << 24)
            end
            fs.code[i] = ins
        end
    end
end

-- Compiles a function body into a child prototype and emits CLOSURE into reg
function Gen:closure(node, reg)
    local parent = self.fs
    local parent_line = self.line
    local fs = new_fs(parent, node.line, node.end_line or node.line)
    self.fs = fs
    fs.numparams = #node.params
    fs.is_vararg = node.is_vararg or false
    fs.name = node.name
    self.line = node.line

    self:enter_block(false)
    for _, p in ipairs(node.params) do
        self:add_local(p, self:reserve())
    end
    if fs.is_vararg then
        self:emit(iABC(OP.VARARGPREP, fs.numparams, 0, 0))
    end
    self:block(node.body)
    self.line = node.end_line or self.line
    self:emit(iABC(OP.RETURN, self:nvarstack(), 1, 0))
    self:leave_block()
    self:finish()

    self.fs = parent
    self.line = parent_line
    table.insert(parent.protos, fs)
    self:emit(iABx(OP.CLOSURE, reg, #parent.protos - 1))
end

---------------------------------------------------------------------------
-- Binary chunk serialization (ldump.c, Lua 5.4)
---------------------------------------------------------------------------
local function dump_chunk(main, source, strip)
    local out = {}
    local function raw(s) out[#out + 1] = s end
    local function byte(b) out[#out + 1] = string.char(b) end
    local function size(x)
        local groups = {}
        repeat
            groups[#groups + 1] = x & 0x7f
            x = x >> 7
        until x == 0
        for i = #groups, 1, -1 do
            byte(i == 1 and (groups[i] | 0x80) or groups[i])
        end
    end
    local function str(s)
        if s == nil then
            size(0)
        else
            size(#s + 1)
            raw(s)
        end
    end

    -- Header
    raw("\27Lua")
    byte(0x54)                    -- version 5.4
    byte(0)                       -- official format
    raw("\x19\x93\r\n\x1a\n")     -- LUAC_DATA
    byte(4)                       -- sizeof(Instruction)
    byte(8)                       -- sizeof(lua_Integer)
    byte(8)                       -- sizeof(lua_Number)
    raw(string.pack("=j", 0x5678))
    raw(string.pack("=n", 370.5))
    byte(#main.upvals)

    local function func(fs, src)
        str(strip and nil or src)
        size(fs.linedefined)
        size(fs.lastlinedefined)
        byte(fs.numparams)
        byte(fs.is_vararg and 1 or 0)
        byte(fs.maxstack)

        size(#fs.code)
        for _, ins in ipairs(fs.code) do raw(string.pack("=I4", ins)) end

        size(#fs.k)
        for _, v in ipairs(fs.k) do
            if type(v) == "string" then
                byte(#v <= MAXSHORTLEN and 4 or 20)   -- LUA_VSHRSTR / LUA_VLNGSTR
                str(v)
            elseif math.type(v) == "integer" then
                byte(3)                               -- LUA_VNUMINT
                raw(string.pack("=j", v))
            else
                byte(19)                              -- LUA_VNUMFLT
                raw(string.pack("=n", v))
            end
        end

        size(#fs.upvals)
        for _, u in ipairs(fs.upvals) do
            byte(u.instack)
            byte(u.idx)
            byte(0)               -- kind: regular variable
        end

        size(#fs.protos)
        for _, p in ipairs(fs.protos) do func(p, nil) end

        -- Debug information
        if strip then
            size(0); size(0); size(0); size(0)
            return
        end
        size(#fs.lineinfo)
        for _, d in ipairs(fs.lineinfo) do byte(d & 0xff) end
        size(#fs.abslineinfo)
        for _, a in ipairs(fs.abslineinfo) do
            size(a.pc)
            size(a.line)
        end
        size(#fs.locvars)
        for _, lv in ipairs(fs.locvars) do
            str(lv.name)
            size(lv.startpc)
            size(lv.endpc)
        end
        size(#fs.upvals)
        for _, u in ipairs(fs.upvals) do str(u.name) end
    end

    func(main, source)
    return table.concat(out)
end

---------------------------------------------------------------------------
-- Public API
---------------------------------------------------------------------------

-- Compiles an AST into the prototype tree (used by the disassembler)
function Lua54.compile_tree(ast)
    local gen = setmetatable({ line = 0 }, Gen)
    local main = new_fs(nil, 0, 0)
    main.is_vararg = true
    main.upvals = { { name = "_ENV", instack = 1, idx = 0, attrib = "" } }
    gen.fs = main

    gen:emit(iABC(OP.VARARGPREP, 0, 0, 0))
    gen:enter_block(false)
    gen:block(ast.body)
    gen:emit(iABC(OP.RETURN, gen:nvarstack(), 1, 0))
    gen:leave_block()
    gen:finish()
    return main
end

-- options.chunkname: source name stored in the chunk (default "=luaforge")
-- options.strip: omit debug information (line numbers and names)
function Lua54.compile(ast, options)
    options = options or {}
    local main = Lua54.compile_tree(ast)
    return dump_chunk(main, options.chunkname or "=luaforge", options.strip)
end

return Lua54
