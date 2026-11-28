-- Lexer module for LuaForge
-- Tokenizes Lua 5.4 source code

local Lexer = {}

-- Token types
local TokenType = {
    NUMBER = "NUMBER",
    STRING = "STRING",
    IDENTIFIER = "IDENTIFIER",
    KEYWORD = "KEYWORD",
    OPERATOR = "OPERATOR",
    DELIMITER = "DELIMITER",
    EOF = "EOF",
}

Lexer.TokenType = TokenType

-- Lua keywords
local keywords = {
    ["and"] = true, ["break"] = true, ["do"] = true, ["else"] = true,
    ["elseif"] = true, ["end"] = true, ["false"] = true, ["for"] = true,
    ["function"] = true, ["goto"] = true, ["if"] = true, ["in"] = true,
    ["local"] = true, ["nil"] = true, ["not"] = true, ["or"] = true,
    ["repeat"] = true, ["return"] = true, ["then"] = true, ["true"] = true,
    ["until"] = true, ["while"] = true
}

-- Multi-character symbols, longest first. Operators take part in
-- expressions; delimiters are punctuation.
local SYMBOLS = {
    { "...", TokenType.DELIMITER },
    { "..", TokenType.OPERATOR }, { "==", TokenType.OPERATOR },
    { "~=", TokenType.OPERATOR }, { "<=", TokenType.OPERATOR },
    { ">=", TokenType.OPERATOR }, { "<<", TokenType.OPERATOR },
    { ">>", TokenType.OPERATOR }, { "//", TokenType.OPERATOR },
    { "::", TokenType.DELIMITER },
}
local SINGLE_OPERATORS = "+-*/%^#&~|<>="
local SINGLE_DELIMITERS = "(){}[];:,."

local SIMPLE_ESCAPES = {
    a = "\a", b = "\b", f = "\f", n = "\n", r = "\r", t = "\t", v = "\v",
    ["\\"] = "\\", ['"'] = '"', ["'"] = "'"
}

function Lexer.new(source)
    local lexer = {
        source = source,
        position = 1,
        line = 1,
        column = 1
    }
    setmetatable(lexer, {__index = Lexer})
    return lexer
end

function Lexer:error(message, line)
    error(("%s at line %d"):format(message, line or self.line), 0)
end

function Lexer:current_char()
    local p = self.position
    if p <= #self.source then
        return self.source:sub(p, p)
    end
    return nil
end

function Lexer:peek_char(offset)
    local pos = self.position + (offset or 1)
    if pos <= #self.source then
        return self.source:sub(pos, pos)
    end
    return nil
end

function Lexer:advance(n)
    for _ = 1, n or 1 do
        local char = self:current_char()
        if not char then return end
        self.position = self.position + 1
        if char == "\n" then
            self.line = self.line + 1
            self.column = 1
        else
            self.column = self.column + 1
        end
    end
end

function Lexer:starts_with(s)
    return self.source:sub(self.position, self.position + #s - 1) == s
end

-- Skips a newline sequence (\n, \r, \n\r or \r\n)
function Lexer:skip_newline()
    local c = self:current_char()
    self:advance()
    local n = self:current_char()
    if (n == "\n" or n == "\r") and n ~= c then
        self:advance()
    end
end

-- Level of a long bracket at the current position ([[ = 0, [==[ = 2), or nil
function Lexer:long_bracket_level()
    if self:current_char() ~= "[" then return nil end
    local p = self.position + 1
    local level = 0
    while self.source:sub(p, p) == "=" do
        level = level + 1
        p = p + 1
    end
    if self.source:sub(p, p) == "[" then return level end
    return nil
end

function Lexer:read_long_string(level, what)
    local start_line = self.line
    self:advance(level + 2)
    -- A newline right after the opening bracket is ignored
    local c = self:current_char()
    if c == "\n" or c == "\r" then self:skip_newline() end

    local close = "]" .. string.rep("=", level) .. "]"
    local parts = {}
    while true do
        c = self:current_char()
        if not c then
            self:error("unfinished long " .. what, start_line)
        elseif c == "]" and self:starts_with(close) then
            self:advance(#close)
            break
        elseif c == "\n" or c == "\r" then
            self:skip_newline()
            parts[#parts + 1] = "\n"
        else
            parts[#parts + 1] = c
            self:advance()
        end
    end
    return table.concat(parts)
end

function Lexer:read_string(quote)
    local start_line = self.line
    local parts = {}
    self:advance() -- opening quote

    while true do
        local c = self:current_char()
        if c == nil or c == "\n" or c == "\r" then
            self:error("unfinished string", start_line)
        elseif c == quote then
            self:advance()
            break
        elseif c == "\\" then
            self:advance()
            local e = self:current_char()
            if e == nil then
                self:error("unfinished string", start_line)
            elseif SIMPLE_ESCAPES[e] then
                parts[#parts + 1] = SIMPLE_ESCAPES[e]
                self:advance()
            elseif e == "\n" or e == "\r" then
                parts[#parts + 1] = "\n"
                self:skip_newline()
            elseif e == "x" then
                local hex = self.source:sub(self.position + 1, self.position + 2)
                if not hex:match("^%x%x$") then self:error("hexadecimal digit expected") end
                parts[#parts + 1] = string.char(tonumber(hex, 16))
                self:advance(3)
            elseif e == "z" then
                self:advance()
                while self:current_char() and self:current_char():match("%s") do
                    local w = self:current_char()
                    if w == "\n" or w == "\r" then self:skip_newline() else self:advance() end
                end
            elseif e:match("%d") then
                local digits = self.source:match("^%d%d?%d?", self.position)
                local value = tonumber(digits)
                if value > 255 then self:error("decimal escape too large") end
                parts[#parts + 1] = string.char(value)
                self:advance(#digits)
            elseif e == "u" then
                local hex = self.source:match("^u{(%x+)}", self.position)
                if not hex then self:error("missing '{' or '}' in \\u{xxxx}") end
                local value = tonumber(hex, 16)
                if value >= 2 ^ 31 then self:error("UTF-8 value too large") end
                parts[#parts + 1] = utf8.char(value)
                self:advance(#hex + 3)
            else
                self:error("invalid escape sequence '\\" .. e .. "'")
            end
        else
            parts[#parts + 1] = c
            self:advance()
        end
    end

    return table.concat(parts)
end

-- Reads a numeral greedily (as Lua does) and validates it with tonumber
function Lexer:read_number()
    local start = self.position
    local expo = "[Ee]"
    if self:starts_with("0x") or self:starts_with("0X") then
        expo = "[Pp]"
        self:advance(2)
    end
    while true do
        local c = self:current_char()
        if c and c:match(expo) then
            self:advance()
            local s = self:current_char()
            if s == "+" or s == "-" then self:advance() end
        elseif c and (c:match("%x") or c == ".") then
            self:advance()
        else
            break
        end
    end
    local text = self.source:sub(start, self.position - 1)
    if not tonumber(text) then
        self:error("malformed number near '" .. text .. "'")
    end
    return text
end

function Lexer:read_identifier()
    local name = self.source:match("^[%a_][%w_]*", self.position)
    self:advance(#name)
    return name
end

function Lexer:create_token(type, value, line, column)
    return {
        type = type,
        value = value,
        line = line or self.line,
        column = column or self.column
    }
end

function Lexer:tokenize()
    local tokens = {}

    -- Skip a shebang line ("#!/usr/bin/lua")
    if self:starts_with("#") then
        while self:current_char() and self:current_char() ~= "\n" do self:advance() end
    end

    while self:current_char() do
        local char = self:current_char()
        local line, column = self.line, self.column

        if char:match("%s") then
            self:advance()

        elseif self:starts_with("--") then
            self:advance(2)
            local level = self:long_bracket_level()
            if level then
                self:read_long_string(level, "comment")
            else
                while self:current_char() and self:current_char() ~= "\n" do
                    self:advance()
                end
            end

        elseif char == '"' or char == "'" then
            table.insert(tokens, self:create_token(TokenType.STRING, self:read_string(char), line, column))

        elseif char == "[" and self:long_bracket_level() then
            local value = self:read_long_string(self:long_bracket_level(), "string")
            table.insert(tokens, self:create_token(TokenType.STRING, value, line, column))

        elseif char:match("%d") or (char == "." and (self:peek_char() or ""):match("%d")) then
            table.insert(tokens, self:create_token(TokenType.NUMBER, self:read_number(), line, column))

        elseif char:match("[%a_]") then
            local value = self:read_identifier()
            local token_type = keywords[value] and TokenType.KEYWORD or TokenType.IDENTIFIER
            table.insert(tokens, self:create_token(token_type, value, line, column))

        else
            local matched = false
            for _, sym in ipairs(SYMBOLS) do
                if self:starts_with(sym[1]) then
                    table.insert(tokens, self:create_token(sym[2], sym[1], line, column))
                    self:advance(#sym[1])
                    matched = true
                    break
                end
            end
            if not matched then
                if SINGLE_OPERATORS:find(char, 1, true) then
                    table.insert(tokens, self:create_token(TokenType.OPERATOR, char, line, column))
                elseif SINGLE_DELIMITERS:find(char, 1, true) then
                    table.insert(tokens, self:create_token(TokenType.DELIMITER, char, line, column))
                else
                    self:error("unexpected character '" .. char .. "'")
                end
                self:advance()
            end
        end
    end

    table.insert(tokens, self:create_token(TokenType.EOF, nil, self.line, self.column))
    return tokens
end

return Lexer
