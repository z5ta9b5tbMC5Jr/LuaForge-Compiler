-- LuaForge - Advanced Lua Subset Compiler
-- Main entry point for the compiler

-- Load modules
local Lexer = require("src.lexer.lexer")
local Parser = require("src.parser.parser")
local Optimizer = require("src.optimizer.optimizer")
local Listing = require("src.codegen.codegen")
local Lua54 = require("src.codegen.lua54")

-- Compiler version
local VERSION = "1.0.0"

-- Compilation phases
local function compile_file(input_file, output_file, options)
    options = options or {}
    local optimization_level = options.optimization_level or 0
    local debug_info = options.debug_info or false
    
    print("LuaForge Compiler v" .. VERSION)
    print("Compiling: " .. input_file)
    
    -- Read source file
    local file = io.open(input_file, "r")
    if not file then
        error("Could not open file: " .. input_file)
    end
    
    local source = file:read("*all")
    file:close()
    
    -- Phase 1: Lexical Analysis
    print("Phase 1: Lexical Analysis...")
    local lexer = Lexer.new(source)
    local tokens = lexer:tokenize()
    
    -- Phase 2: Syntactic Analysis
    print("Phase 2: Syntactic Analysis...")
    local parser = Parser.new(tokens)
    local ast = parser:parse()
    
    -- Phase 3: Optimization
    if optimization_level > 0 then
        print("Phase 3: Optimization (Level " .. optimization_level .. ")...")
        local optimizer = Optimizer.new()
        
        if optimization_level >= 1 then
            ast = optimizer:constant_folding(ast)
            ast = optimizer:dead_code_elimination(ast)
        end
        
        if optimization_level >= 2 then
            ast = optimizer:peephole_optimization(ast)
        end
    else
        print("Phase 3: Optimization (Skipped)...")
    end
    
    -- Phase 4: Code Generation
    local bytecode
    if options.listing then
        print("Phase 4: Instruction Listing...")
        bytecode = Listing.generate(ast, input_file)
    else
        print("Phase 4: Lua 5.4 Bytecode Generation...")
        bytecode = Lua54.compile(ast, {
            chunkname = "@" .. input_file,
            strip = options.strip
        })
    end

    -- Write output file (binary mode: the chunk is not text)
    local out_file = io.open(output_file, options.listing and "w" or "wb")
    if not out_file then
        error("Could not create output file: " .. output_file)
    end
    
    out_file:write(bytecode)
    out_file:close()
    
    print("Compilation completed successfully!")
    print("Output: " .. output_file)
end

-- Command line interface
local function show_usage()
    print("LuaForge Compiler v" .. VERSION)
    print("Usage: lua luaforge.lua <command> [options]")
    print("")
    print("Commands:")
    print("  compile <input.lua>     Compile Lua file to Lua 5.4 bytecode")
    print("")
    print("Options:")
    print("  -o <output>            Specify output file")
    print("  -O <level>             Optimization level (0-2, default: 0)")
    print("  -s                     Strip debug information (line numbers, names)")
    print("  -S                     Write a human-readable instruction listing instead")
    print("")
    print("Examples:")
    print("  lua luaforge.lua compile script.lua")
    print("  lua luaforge.lua compile script.lua -o script.luac")
    print("  lua luaforge.lua compile script.lua -O 2")
end

-- Parse command line arguments
local function parse_args(args)
    if #args == 0 then
        show_usage()
        return
    end
    
    local command = args[1]
    
    if command == "compile" then
        if #args < 2 then
            print("Error: No input file specified")
            show_usage()
            return
        end
        
        local input_file = args[2]
        local output_file = input_file:gsub("%.lua$", ".luac")
        local options = {
            optimization_level = 0,
            debug_info = false,
            listing = false
        }
        
        -- Parse options
        local i = 3
        while i <= #args do
            local arg = args[i]
            
            if arg == "-o" then
                i = i + 1
                if i <= #args then
                    output_file = args[i]
                else
                    print("Error: -o requires an argument")
                    return
                end
            elseif arg == "-O" then
                i = i + 1
                if i <= #args then
                    local level = tonumber(args[i])
                    if level and level >= 0 and level <= 2 then
                        options.optimization_level = level
                    else
                        print("Error: Invalid optimization level. Use 0, 1, or 2")
                        return
                    end
                else
                    print("Error: -O requires an argument")
                    return
                end
            elseif arg == "-g" then
                -- Debug information is included by default (kept for compatibility)
                options.debug_info = true
            elseif arg == "-s" then
                options.strip = true
            elseif arg == "-S" then
                options.listing = true
            else
                print("Error: Unknown option: " .. arg)
                show_usage()
                return
            end
            
            i = i + 1
        end
        
        -- Compile the file
        local success, err = pcall(compile_file, input_file, output_file, options)
        if not success then
            print("Compilation failed: " .. err)
            os.exit(1)
        end
    else
        print("Error: Unknown command: " .. command)
        show_usage()
        os.exit(1)
    end
end

-- Main entry point
parse_args(arg)