-- Prefer the joint fivegram in the user directory, then the shared directory.
local fivegram=require("tiger_sentence_fivegram")
local M={}
function M.new(performance)
    local reader={BOS="\2",EOS="\3"}
    function reader.candidate_paths(user, shared)
        local paths={}
        if not user and rime_api then
            user=rime_api.get_user_data_dir and rime_api.get_user_data_dir()
            shared=rime_api.get_shared_data_dir and rime_api.get_shared_data_dir()
        end
        if user and user~="" then
            paths[#paths+1]=user.."/models/joint-fivegram.bin"
            paths[#paths+1]=user.."/joint-fivegram.bin"
        end
        if shared and shared~="" and shared~=user then
            paths[#paths+1]=shared.."/models/joint-fivegram.bin"
        end
        return paths
    end
    function reader.load(path,limits)
        local file=assert(io.open(path,"rb"),"cannot open fivegram: "..path)
        local magic=file:read(8);file:close()
        assert(magic=="TCSKNM03","unsupported sentence model; install the Q8 fivegram")
        return fivegram.load(path,limits)
    end
    function reader.try_load(limits, paths)
        local failures={}
        for _,path in ipairs(paths or reader.candidate_paths()) do
            local file=io.open(path,"rb")
            if file then
                file:close()
                local ok,model=pcall(reader.load,path,limits)
                if ok then return model,nil end
                failures[#failures+1]=path..": "..tostring(model)
            end
        end
        return nil,#failures>0 and table.concat(failures," | ") or "no sentence fivegram model found"
    end
    return reader
end
return M
