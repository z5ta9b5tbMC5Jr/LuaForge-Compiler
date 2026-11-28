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

-- Metamethod events used by OP_MMBIN (ltm.h)
local TM = { ADD = 6, SUB = 7, MUL = 8, MOD = 9, POW = 10, DIV = 11, IDIV = 12 }

local MAXARG_A = 255
local MAXARG_C = 255
local MAXARG_Bx = (1 << 17) - 1
local OFFSET_sBx = MAXARG_Bx >> 1
local OFFSET_sJ = ((1 << 25) - 1) >> 1
local MAXREGS = 255
local LFIELDS_PER_FLUSH = 50
local MAXSHORTLEN = 40

local function iABC(op, a, b, c, k)
    assert(a >= 0 and a <= MAXARG_A and b >= 0 and b <= 255 and c >= 0 and c <= MAXARG_C,
        "instruction argument out of range")
    return op | (a << 7) | ((k or 0) << 15) | (b << 16) | (c << 24)
end

local function iABx(op, a, bx)
    assert(bx >= 0 and bx <= MAXARG_Bx, "Bx argument out of range")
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

---------------------------------------------------------------------------
-- Function state
---------------------------------------------------------------------------
local Gen = {}
Gen.__index = Gen

local function new_fs(parent)
    return {
        parent = parent,
        code = {},
        k = {},
        kmap = {},
        protos = {},
        upvals = {},      -- { name, instack, idx }
        actvars = {},     -- active locals: { name, reg, block }
        locvars = {},     -- debug info: { name, startpc, endpc }
        freereg = 0,
        maxstack = 2,
        block = nil,
        needclose = false,
        numparams = 0,
        is_vararg = false,
    }
end

function Gen:emit(ins)
    local fs = self.fs
    table.insert(fs.code, ins)
    return #fs.code - 1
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
    if n > fs.maxstack then
        if n > MAXREGS then
            error("function or expression needs too many registers")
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
-- Blocks and variables
---------------------------------------------------------------------------
function Gen:enter_block(isloop)
    local fs = self.fs
    fs.block = {
        prev = fs.block,
        nactvar = #fs.actvars,
        upval = false,
        isloop = isloop,
        breaks = {},
    }
    return fs.block
end

function Gen:leave_block()
    local fs = self.fs
    local bl = fs.block
    -- A captured local must be closed before its register is reused
    if bl.upval and bl.prev then
        self:emit(iABC(OP.CLOSE, bl.nactvar, 0, 0))
    end
    for i = #fs.actvars, bl.nactvar + 1, -1 do
        local v = table.remove(fs.actvars)
        if v.debug then v.debug.endpc = self:pc() end
    end
    fs.block = bl.prev
    self:set_free(#fs.actvars)
    return bl
end

function Gen:add_local(name, reg)
    local fs = self.fs
    local v = { name = name, reg = reg, block = fs.block }
    if name:sub(1, 1) ~= "(" or self.debug then
        v.debug = { name = name, startpc = self:pc(), endpc = 0 }
        table.insert(fs.locvars, v.debug)
    end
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
        if u.name == name then return i - 1 end
    end
end

-- Returns "local", reg | "upval", index | "global"
local function resolve(fs, name)
    local v = find_local(fs, name)
    if v then return "local", v.reg, v end
    local u = find_upval(fs, name)
    if u then return "upval", u end
    if not fs.parent then return "global" end

    local kind, idx, var = resolve(fs.parent, name)
    if kind == "global" then return "global" end
    if kind == "local" then
        var.block.upval = true
        fs.parent.needclose = true
        table.insert(fs.upvals, { name = name, instack = 1, idx = idx })
    else
        table.insert(fs.upvals, { name = name, instack = 0, idx = idx })
    end
    return "upval", #fs.upvals - 1
end

function Gen:env()
    local kind, idx = resolve(self.fs, "_ENV")
    assert(kind == "upval", "_ENV must be an upvalue")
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
}

-- { opcode, swap operands, k }
local COMPARE = {
    ["=="] = { OP.EQ, false, 1 }, ["~="] = { OP.EQ, false, 0 },
    ["<"] = { OP.LT, false, 1 }, [">"] = { OP.LT, true, 1 },
    ["<="] = { OP.LE, false, 1 }, [">="] = { OP.LE, true, 1 },
}

local UNARY = { ["-"] = OP.UNM, ["not"] = OP.NOT, ["#"] = OP.LEN }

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

function Gen:global_get(name, r)
    local env = self:env()
    local k = self:add_k(name)
    if k <= MAXARG_C and #name <= MAXSHORTLEN then
        self:emit(iABC(OP.GETTABUP, r, env, k))
    else
        local save = self.fs.freereg
        self:emit(iABC(OP.GETUPVAL, r, env, 0))
        local kr = self:reserve()
        self:load_k(kr, k)
        self:emit(iABC(OP.GETTABLE, r, r, kr))
        self:set_free(save)
    end
end

function Gen:global_set(name, vreg)
    local env = self:env()
    local k = self:add_k(name)
    if k <= 255 and #name <= MAXSHORTLEN then
        self:emit(iABC(OP.SETTABUP, env, k, vreg))
    else
        local save = self.fs.freereg
        local t = self:reserve()
        self:emit(iABC(OP.GETUPVAL, t, env, 0))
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

-- Compiles `e` into the already reserved register r
function Gen:expr_into(e, r)
    local t = e.type
    local save = self.fs.freereg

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

    elseif t == "MemberExpression" then
        local o = self:expr_any(e.object)
        local k = self:expr_any(e.property)
        self:emit(iABC(OP.GETTABLE, r, o, k))

    elseif t == "UnaryExpression" then
        local op = UNARY[e.operator] or error("Unknown unary operator: " .. tostring(e.operator))
        local o = self:expr_any(e.operand)
        self:emit(iABC(op, r, o, 0))

    elseif t == "BinaryExpression" then
        local op = e.operator
        if ARITH[op] then
            local l = self:expr_any(e.left)
            local rr = self:expr_any(e.right)
            self:emit(iABC(ARITH[op][1], r, l, rr))
            -- Fallback to metamethods; skipped by the VM when the fast path succeeds
            self:emit(iABC(OP.MMBIN, l, rr, ARITH[op][2]))
        elseif COMPARE[op] then
            local c = COMPARE[op]
            local l = self:expr_any(e.left)
            local rr = self:expr_any(e.right)
            if c[2] then l, rr = rr, l end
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
                for i = 2, #operands do self:expr_next(operands[i]) end
                self:emit(iABC(OP.CONCAT, base, #operands, 0))
            end)
        else
            error("Unknown binary operator: " .. tostring(op))
        end

    elseif t == "FunctionCall" then
        self:at_top(r, function(base) self:call(e, base, 1) end)

    elseif t == "TableLiteral" then
        self:at_top(r, function(base) self:table_constructor(e, base) end)

    else
        error("Cannot compile expression of type " .. tostring(t))
    end

    self:set_free(save)
end

-- Compiles a call with the function in `base` (base must be the top register).
-- nresults = -1 means "all results" (multret).
function Gen:call(e, base, nresults)
    self:expr_into(e.callee, base)
    self:set_free(base + 1)

    local args = e.arguments
    local multret = false
    for i, arg in ipairs(args) do
        if i == #args and arg.type == "FunctionCall" then
            local r = self:reserve()
            self:call(arg, r, -1)
            multret = true
        else
            self:expr_next(arg)
        end
    end

    local b = multret and 0 or (#args + 1)
    self:emit(iABC(OP.CALL, base, b, nresults + 1))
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

    local elements = e.elements or {}
    local pending, stored = 0, 0
    for i, el in ipairs(elements) do
        if i == #elements and el.type == "FunctionCall" then
            local r = self:reserve()
            self:call(el, r, -1)
            self:set_list(base, 0, stored)  -- B = 0: up to the stack top
            pending = 0
        else
            self:expr_next(el)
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

    for _, field in ipairs(e.fields or {}) do
        local k = self:expr_any(field.key)
        local v = self:expr_any(field.value)
        self:emit(iABC(OP.SETTABLE, base, k, v))
        self:set_free(base + 1)
    end
end

-- Evaluates `exps` into `nvars` consecutive registers starting at the top
function Gen:adjust_assign(nvars, exps)
    local base = self.fs.freereg
    local nexps = #exps
    for i, e in ipairs(exps) do
        if i == nexps and e.type == "FunctionCall" then
            local extra = math.max(nvars - nexps + 1, 0)
            local r = self:reserve()
            self:call(e, r, extra)
            self:set_free(r + extra)
        else
            self:expr_next(e)
        end
    end
    local last_is_call = nexps > 0 and exps[nexps].type == "FunctionCall"
    if nexps < nvars and not last_is_call then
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

function Gen:store_var(name, vreg)
    local kind, idx = resolve(self.fs, name)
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

function Gen:statement(s)
    local t = s.type

    if t == "VariableDeclaration" then
        local base = self.fs.freereg
        self:adjust_assign(#s.names, s.inits or {})
        for i, name in ipairs(s.names) do
            self:add_local(name, base + i - 1)
        end

    elseif t == "Assignment" then
        if s.left.type == "Identifier" then
            local v = self:expr_next(s.right)
            self:store_var(s.left.name, v)
        elseif s.left.type == "MemberExpression" then
            local o = self:expr_any(s.left.object)
            local k = self:expr_any(s.left.property)
            local v = self:expr_any(s.right)
            self:emit(iABC(OP.SETTABLE, o, k, v))
        else
            error("Invalid assignment target")
        end

    elseif t == "ExpressionStatement" then
        local e = s.expression
        if e.type ~= "FunctionCall" then
            error("Only function calls can be used as statements")
        end
        local base = self:reserve()
        self:call(e, base, 0)

    elseif t == "FunctionDeclaration" then
        if s.is_local then
            local reg = self:reserve()
            self:add_local(s.name, reg)  -- visible inside its own body (recursion)
            self:closure(s, reg)
        else
            local reg = self:reserve()
            self:closure(s, reg)
            self:store_var(s.name, reg)
        end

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

        local prep = self:emit(iABx(OP.FORPREP, base, 0))
        self:enter_block(false)
        self:add_local(s.variable, self:reserve())
        self:block(s.body)
        self:leave_block()

        local loop = self:pc()
        self.fs.code[prep + 1] = iABx(OP.FORPREP, base, loop - (prep + 1))
        self:emit(iABx(OP.FORLOOP, base, (loop + 1) - (prep + 1)))

        local bl = self:leave_block()
        for _, j in ipairs(bl.breaks) do self:patch(j, self:pc()) end

    elseif t == "ReturnStatement" then
        local values = s.values or {}
        local n = #values
        if n == 0 then
            self:emit(iABC(OP.RETURN, self:nvarstack(), 1, 0))
        elseif n == 1 and values[1].type ~= "FunctionCall" then
            local r = self:expr_any(values[1])
            self:emit(iABC(OP.RETURN, r, 2, 0))
        else
            local base = self.fs.freereg
            local multret = false
            for i, v in ipairs(values) do
                if i == n and v.type == "FunctionCall" then
                    self:call(v, self:reserve(), -1)
                    multret = true
                else
                    self:expr_next(v)
                end
            end
            self:emit(iABC(OP.RETURN, base, multret and 0 or n + 1, 0))
        end

    elseif t == "BreakStatement" then
        local bl = self.fs.block
        while bl and not bl.isloop do bl = bl.prev end
        if not bl then error("'break' outside a loop") end
        -- Close upvalues of locals declared inside the loop (harmless if none)
        self:emit(iABC(OP.CLOSE, bl.nactvar, 0, 0))
        table.insert(bl.breaks, self:jump())

    elseif t == "Program" then
        -- Produced by the optimizer when flattening blocks
        self:block(s.body)

    else
        error("Cannot compile statement of type " .. tostring(t))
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

function Gen:closure(node, reg)
    local parent = self.fs
    local fs = new_fs(parent)
    self.fs = fs
    fs.numparams = #node.params
    fs.name = node.name

    self:enter_block(false)
    for _, p in ipairs(node.params) do
        self:add_local(p, self:reserve())
    end
    self:block(node.body)
    self:emit(iABC(OP.RETURN, self:nvarstack(), 1, 0))
    self:leave_block()
    self:finish()

    self.fs = parent
    table.insert(parent.protos, fs)
    self:emit(iABx(OP.CLOSURE, reg, #parent.protos - 1))
end

---------------------------------------------------------------------------
-- Binary chunk serialization (ldump.c, Lua 5.4)
---------------------------------------------------------------------------
local function dump_chunk(main, source, with_debug)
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
        str(src)
        size(0)                   -- linedefined
        size(0)                   -- lastlinedefined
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
        size(0)                   -- lineinfo
        size(0)                   -- abslineinfo
        if with_debug then
            size(#fs.locvars)
            for _, lv in ipairs(fs.locvars) do
                str(lv.name)
                size(lv.startpc)
                size(lv.endpc)
            end
            size(#fs.upvals)
            for _, u in ipairs(fs.upvals) do str(u.name) end
        else
            size(0)
            size(0)
        end
    end

    func(main, source)
    return table.concat(out)
end

---------------------------------------------------------------------------
-- Public API
---------------------------------------------------------------------------

-- options.chunkname: source name stored in the chunk (default "=luaforge")
-- options.debug_info: include local and upvalue names
function Lua54.compile(ast, options)
    options = options or {}
    local gen = setmetatable({ debug = options.debug_info }, Gen)
    local main = new_fs(nil)
    main.is_vararg = true
    main.upvals = { { name = "_ENV", instack = 1, idx = 0 } }
    gen.fs = main

    gen:emit(iABC(OP.VARARGPREP, 0, 0, 0))
    gen:enter_block(false)
    gen:block(ast.body)
    gen:emit(iABC(OP.RETURN, gen:nvarstack(), 1, 0))
    gen:leave_block()
    gen:finish()

    return dump_chunk(main, options.chunkname or "=luaforge", options.debug_info)
end

return Lua54
