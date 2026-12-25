-- TCSKNM03 paged character and character/pronunciation fivegram reader.
-- Pure Lua: intentionally avoids string.pack/unpack so LuaJIT 5.1 can use it.
local M = {}
local LN10 = math.log(10)
local HEADER_SIZE = 256
local BUCKET_META_SIZE = 40
local INDEX_ENTRY_SIZE = 16

local function bytes(s, p, n)
    local values = {string.byte(s, p, p + n - 1)}
    if #values ~= n then error("truncated TCSKNM03") end
    return values
end

local function u16(s, p)
    local a,b = string.byte(s,p,p+1)
    if not b then error("truncated u16") end
    return a + b * 256
end

local function u32(s, p)
    local a,b,c,d = string.byte(s,p,p+3)
    if not d then error("truncated u32") end
    return a + b*256 + c*65536 + d*16777216
end

local function i32(s, p)
    local value = u32(s,p)
    return value >= 2147483648 and value - 4294967296 or value
end

local function u64(s, p)
    local low = u32(s,p)
    local high = u32(s,p+4)
    local value = low + high * 4294967296
    if value > 9007199254740991 then error("TCSKNM03 offset exceeds exact Lua number") end
    return value
end

local function f32(s, p)
    if string.unpack then return (string.unpack("<f", s, p)) end
    local bits = u32(s, p)
    local sign = bits >= 2147483648 and -1 or 1
    local exponent = math.floor(bits / 8388608) % 256
    local fraction = bits % 8388608 / 8388608
    assert(exponent < 255, "non-finite TCSKNM03 codebook value")
    if exponent == 0 then return sign * fraction * 2^-126 end
    return sign * (1 + fraction) * 2^(exponent - 127)
end

local function id_bytes(id)
    return string.char(id % 256, math.floor(id / 256))
end

local function history_id(history, index)
    return u16(history, (index - 1) * 2 + 1)
end

local function cache_new(limit)
    return {values={}, keys={}, next=1, count=0, limit=math.max(1, limit or 16)}
end

local function cache_put(cache, key, value)
    if cache.keys[cache.next] then
        -- Leave spare hash slots. Removing just one entry at a power-of-two
        -- capacity can make Lua rehash the entire table on every insertion.
        for i=0,math.ceil(cache.limit/4)-1 do
            local slot=(cache.next+i-1)%cache.limit+1
            local old=cache.keys[slot]
            if old then
                cache.values[old]=nil; cache.keys[slot]=nil
                cache.count=cache.count-1
            end
        end
    end
    cache.keys[cache.next] = key
    cache.values[key] = value
    cache.count=cache.count+1
    cache.next = cache.next % cache.limit + 1
    return value
end

local function read_at(file, offset, count)
    assert(file:seek("set", offset), "cannot seek TCSKNM03")
    local data = file:read(count)
    assert(data and #data == count, "truncated TCSKNM03")
    return data
end

local function decode_probability(q, quant)
    if quant.probabilities then return f32(quant.probabilities, q * 4 + 1) end
    return quant.pmin + q * quant.pstep
end

local function decode_backoff(q, quant)
    if quant.backoffs then return f32(quant.backoffs, q * 4 + 1) end
    if q == 0 then return 0.0 end
    return quant.bmin + (q - 1) * quant.bstep
end

local function parse_header(data, actual_size)
    assert(#data == HEADER_SIZE and data:sub(1,8) == "TCSKNM03", "not a TCSKNM03 model")
    local version=u32(data,9)
    assert((version == 1 or version == 2 or version == 3) and u32(data,13) == HEADER_SIZE,
        "unsupported TCSKNM03 version")
    assert(u64(data,17) == actual_size, "TCSKNM03 size mismatch")
    assert(u32(data,25) == 5 and u32(data,33) == 256, "invalid TCSKNM03 layout")
    local result = {
        file_size=actual_size, vocab_count=u32(data,29), index_stride=u32(data,37),
        vocab_offset=u64(data,41), vocab_bytes=u64(data,49),
        unknown=u16(data,57), bos=u16(data,59), eos=u16(data,61),
        sections={}, quant={}, version=version, joint=version==3, quant_bytes=version==1 and 2 or 1
    }
    for i=0,3 do
        local p = 65 + i*24
        result.sections[i+2] = {
            directory_offset=u64(data,p),
            block_count=u64(data,p+8),
            record_count=u64(data,p+16)
        }
    end
    for i=0,4 do
        local p=161+i*16
        if result.joint then
            result.quant[i+1] = {probability_offset=u64(data,p), backoff_offset=u64(data,p+8)}
        else
            local scale = version==2 and 1e9 or 1e12
            result.quant[i+1] = {
                pmin=i32(data,p)/1e7, pstep=u32(data,p+4)/scale,
                bmin=i32(data,p+8)/1e7, bstep=u32(data,p+12)/scale
            }
        end
    end
    return result
end

local function parse_bucket(data, p)
    return {
        blocks_offset=u64(data,p), blocks_bytes=u64(data,p+8),
        index_offset=u64(data,p+16), index_count=u32(data,p+24),
        block_count=u32(data,p+28), record_count=u64(data,p+32)
    }
end

function M.load(path, limits)
    local file = assert(io.open(path,"rb"), "cannot open fivegram: "..path)
    local ok, result = pcall(function()
        local actual = assert(file:seek("end"))
        local header = parse_header(read_at(file,0,HEADER_SIZE), actual)
        local qbytes=header.quant_bytes
        local read_q=qbytes==1 and string.byte or u16
        local successor_bytes=2+qbytes
        -- Joint models use 16-bit unigram codebook indices and 8-bit
        -- indices for the other orders. A block stores its history's backoff.
        local unigram_bytes=header.joint and 2 or qbytes
        local read_unigram=unigram_bytes==2 and u16 or string.byte
        if header.joint then
            for order, quant in ipairs(header.quant) do
                local size=order==1 and 65536*4 or 256*4
                quant.probabilities=read_at(file,quant.probability_offset,size)
                quant.backoffs=read_at(file,quant.backoff_offset,size)
            end
        end
        local directories={}
        for order=2,5 do
            local raw=read_at(file,header.sections[order].directory_offset,256*BUCKET_META_SIZE)
            local values={}
            for bucket=0,255 do values[bucket]=parse_bucket(raw,bucket*BUCKET_META_SIZE+1) end
            directories[order]=values
        end

        local vocab_raw=read_at(file,header.vocab_offset,header.vocab_bytes)
        local token_ids, readings, unigram_p = {}, {}, {}
        local p=1
        for id=0,header.vocab_count-1 do
            local length=u16(vocab_raw,p); p=p+2
            local token=vocab_raw:sub(p,p+length-1); p=p+length
            local pq=read_unigram(vocab_raw,p); p=p+unigram_bytes*2
            token_ids[token]=id
            unigram_p[id+1]=decode_probability(pq,header.quant[1])
            if header.joint then
                local char=token:match("^([^/]+)/")
                if char then
                    local ids=readings[char] or {}
                    ids[#ids+1]=id
                    readings[char]=ids
                end
            end
        end
        assert(p-1 == #vocab_raw, "invalid TCSKNM03 vocabulary")

        local index_limit=(limits and limits.index_pages) or 64
        local page_limit=(limits and limits.page_bytes) or 8*1024*1024
        local index_cache=cache_new(index_limit)
        local context_limit=(limits and limits.context_entries) or 16384
        local step_limit=(limits and limits.logp_entries) or 32768
        local eos_limit=(limits and limits.eos_entries) or step_limit
        local contexts,steps=cache_new(context_limit),cache_new(step_limit)
        local eos_contexts=cache_new(eos_limit)
        local eos_scores=cache_new(eos_limit)
        local diagnostics=false
        local counters={step_hits=0,step_misses=0,context_hits=0,context_misses=0}
        local pages={values={}, keys={}, sizes={}, next=1, bytes=0, limit=page_limit, slots=math.max(8,index_limit*4)}

        local function page_put(key,value)
            while pages.values[key] == nil and pages.bytes + #value > pages.limit do
                local old=pages.keys[pages.next]
                if not old then break end
                pages.values[old]=nil
                pages.bytes=pages.bytes-(pages.sizes[old] or 0)
                pages.sizes[old]=nil
                pages.keys[pages.next]=nil
                pages.next=pages.next%pages.slots+1
            end
            local old=pages.keys[pages.next]
            if old then
                pages.values[old]=nil
                pages.bytes=pages.bytes-(pages.sizes[old] or 0)
                pages.sizes[old]=nil
            end
            pages.keys[pages.next]=key; pages.next=pages.next%pages.slots+1
            pages.values[key]=value; pages.sizes[key]=#value; pages.bytes=pages.bytes+#value
            return value
        end

        local function get_index(order,bucket,meta)
            local key=order*256+bucket
            local data=index_cache.values[key]
            if data then return data end
            data=meta.index_count>0 and read_at(file,meta.index_offset,meta.index_count*INDEX_ENTRY_SIZE) or ""
            return cache_put(index_cache,key,data)
        end

        local byte=string.byte
        local function compare_block(data,p,history,start,context_len)
            local h=start*2-1
            for offset=0,(context_len-1)*2,2 do
                local al,ah=byte(data,p+offset,p+offset+1)
                local bl,bh=byte(history,h+offset,h+offset+1)
                if ah~=bh then return ah-bh end
                if al~=bl then return al-bl end
            end
            return 0
        end

        local function get_page(key,offset,length)
            local data=pages.values[key]
            if not data then data=page_put(key,read_at(file,offset,length)) end
            return data
        end

        local function successor(meta,data,target,order)
            local lo,hi=0,meta.count
            -- When EOS has ID zero it can only be the first successor.
            while target~=0 and lo<hi do
                local mid=math.floor((lo+hi)/2)
                local value=u16(data,meta.successors+mid*successor_bytes)
                if value<target then lo=mid+1 else hi=mid end
            end
            if lo<meta.count and u16(data,meta.successors+lo*successor_bytes)==target then
                return decode_probability(read_q(data,meta.successors+lo*successor_bytes+2),header.quant[order]),meta.bow,true
            end
            return nil,meta.bow,false
        end

        local function history_page(order,history,start)
            local bucket=history_id(history,start)%256
            local meta=directories[order][bucket]
            if meta.block_count==0 or meta.index_count==0 then return end
            local index=get_index(order,bucket,meta)
            local low,high=0,meta.index_count
            while low<high do
                local mid=math.floor((low+high)/2)
                if compare_block(index,mid*INDEX_ENTRY_SIZE+1,history,start,order-1)<=0 then low=mid+1 else high=mid end
            end
            if low==0 then return end
            local entry=low-1
            local ip=entry*INDEX_ENTRY_SIZE+1
            local offset=u64(index,ip+8)
            local finish=meta.index_offset
            if entry+1<meta.index_count then finish=u64(index,ip+INDEX_ENTRY_SIZE+8) end
            return order..":"..bucket..":"..entry,offset,finish-offset
        end

        local function lookup(order,history,start,target)
            local context_len=order-1
            -- Fixed-width IDs make history length part of the key's identity.
            -- Store offsets, not page strings: metadata cannot pin evicted pages.
            local context_key=history:sub(start*2-1,(start+context_len-1)*2)
            local cached=contexts.values[context_key]
            if cached~=nil then
                if diagnostics then counters.context_hits=counters.context_hits+1 end
                if cached==false then return nil,0.0,false end
                return successor(cached,get_page(cached.key,cached.offset,cached.length),target,order)
            end
            if diagnostics then counters.context_misses=counters.context_misses+1 end
            local page_key,offset,length=history_page(order,history,start)
            if not page_key then cache_put(contexts,context_key,false); return nil,0.0,false end
            local data=get_page(page_key,offset,length)
            local pos=1
            local bow_bytes=header.joint and order==2 and 2 or qbytes
            local read_bow=bow_bytes==2 and u16 or string.byte
            local block_header=context_len*2+bow_bytes+2
            while pos<=#data do
                local compared=compare_block(data,pos,history,start,context_len)
                local bowq=read_bow(data,pos+context_len*2)
                local count=u16(data,pos+context_len*2+bow_bytes)
                local successors=pos+block_header
                if compared==0 then
                    local located={key=page_key,offset=offset,length=length,
                        successors=successors,count=count,bow=decode_backoff(bowq,header.quant[order-1])}
                    cache_put(contexts,context_key,located)
                    return successor(located,data,target,order)
                elseif compared>0 then
                    cache_put(contexts,context_key,false)
                    return nil,0.0,false
                end
                pos=successors+count*successor_bytes
            end
            cache_put(contexts,context_key,false)
            return nil,0.0,false
        end

        local function token_id(token)
            if token=="\2" then return header.bos end
            if token=="\3" then return header.eos end
            return token_ids[token]
        end

        local model={path=path,bytes=actual,format="TCSKNM03",version=header.version,
            joint=header.joint,quant_bits=qbytes*8,order=5,bos_id=header.bos}
        local function score_history(history,id)
            local count=math.floor(#history/2)
            local total=0.0
            local maximum=math.min(4,count)
            for context_len=maximum,1,-1 do
                local start=count-context_len+1
                local probability,bow,observed=lookup(context_len+1,history,start,id)
                if observed then return (total+probability)*LN10 end
                total=total+bow
            end
            local probability=unigram_p[id+1] or unigram_p[header.unknown+1]
            return (total+probability)*LN10
        end
        local function cached_score(history,id)
            local key=history..id_bytes(id)
            local score=steps.values[key]
            if score==nil then
                if diagnostics then counters.step_misses=counters.step_misses+1 end
                score=score_history(history,id)
                -- Do not cache exceptional/non-finite results.
                assert(score==score and math.abs(score)<math.huge,"non-finite TCSKNM03 score")
                cache_put(steps,key,score)
            elseif diagnostics then counters.step_hits=counters.step_hits+1 end
            return score
        end
        local aliases={nue="nve",lue="lve"}
        local function pack_history(lm1,lm2,lm3,lm4,count)
            if count<=1 then return id_bytes(lm1) end
            if count==2 then return id_bytes(lm2)..id_bytes(lm1) end
            if count==3 then return id_bytes(lm3)..id_bytes(lm2)..id_bytes(lm1) end
            return id_bytes(lm4)..id_bytes(lm3)..id_bytes(lm2)..id_bytes(lm1)
        end

        -- A cached outcome holds either an observed EOS probability or the
        -- backoff to add before looking up the shorter history.
        local no_context={bow=0.0}
        local function eos_outcome(order,data,block,bow_bytes)
            local context_end=block+(order-1)*2
            local count=u16(data,context_end+bow_bytes)
            local read_bow=bow_bytes==2 and u16 or string.byte
            local bow=decode_backoff(read_bow(data,context_end),header.quant[order-1])
            local probability=successor({
                successors=context_end+bow_bytes+2,count=count,bow=bow
            },data,header.eos,order)
            if probability then return {probability=probability} end
            return bow==0 and no_context or {bow=bow}
        end

        local function eos_lookups(queries,order)
            local groups={}
            local context_len=order-1
            for history,query in pairs(queries) do
                local outcome=eos_contexts.values[history]
                if outcome then
                    query.outcome=outcome
                else
                    local key,offset,length=history_page(order,history,1)
                    if key then
                        local group=groups[key]
                        if not group then
                            group={offset=offset,length=length,histories={}}
                            groups[key]=group
                        end
                        group.histories[#group.histories+1]=history
                    else
                        query.outcome=cache_put(eos_contexts,history,no_context)
                    end
                end
            end
            local bow_bytes=header.joint and order==2 and 2 or qbytes
            local count_offset=context_len*2+bow_bytes
            local function less(a,b)
                return compare_block(a,1,b,1,context_len)<0
            end
            for key,group in pairs(groups) do
                table.sort(group.histories,less)
                local data=get_page(key,group.offset,group.length)
                local block=1
                for _,history in ipairs(group.histories) do
                    local outcome=no_context
                    while block<=#data do
                        local compared=compare_block(data,block,history,1,context_len)
                        if compared==0 then outcome=eos_outcome(order,data,block,bow_bytes) end
                        if compared>=0 then break end
                        block=block+count_offset+2+u16(data,block+count_offset)*successor_bytes
                    end
                    queries[history].outcome=cache_put(eos_contexts,history,outcome)
                end
            end
        end

        function model.score_eos(states,other_states)
            assert(file,"closed TCSKNM03")
            local orders,scores={{},{},{},{}},{}
            local function add_states(group)
                for _,state in ipairs(group) do
                    local history=pack_history(state.a,state.b,state.c,state.d,state.count)
                    local score=eos_scores.values[history]
                    if score then
                        scores[state]=score
                    else
                        local queries=orders[#history/2]
                        local query=queries[history]
                        if not query then
                            query={paths={}}
                            queries[history]=query
                        end
                        local path=query.paths[1]
                        if not path then
                            path={history=history,total=0.0,states={}}
                            query.paths[1]=path
                        end
                        path.states[#path.states+1]=state
                    end
                end
            end
            add_states(states)
            if other_states then add_states(other_states) end
            local unigram=unigram_p[header.eos+1] or unigram_p[header.unknown+1]
            for length=4,1,-1 do
                local queries=orders[length]
                if next(queries) then eos_lookups(queries,length+1) end
                for history,query in pairs(queries) do
                    local outcome=query.outcome
                    if outcome.probability or length==1 then
                        for _,path in ipairs(query.paths) do
                            local total=path.total
                            if not outcome.probability then total=total+outcome.bow end
                            local score=(total+(outcome.probability or unigram))*LN10
                            cache_put(eos_scores,path.history,score)
                            for _,state in ipairs(path.states) do scores[state]=score end
                        end
                    else
                        local suffix=history:sub(3)
                        local shorter=orders[length-1][suffix]
                        if not shorter then
                            shorter={paths={}}
                            orders[length-1][suffix]=shorter
                        end
                        for _,path in ipairs(query.paths) do
                            path.total=path.total+outcome.bow
                            shorter.paths[#shorter.paths+1]=path
                        end
                    end
                end
            end
            return scores
        end

        function model.step(lm1,lm2,lm3,lm4,count,target,spelling)
            assert(file,"closed TCSKNM03")
            local history=pack_history(lm1,lm2,lm3,lm4,count)
            local id=token_id(target)
            if header.joint and spelling then
                id=token_ids[target.."/"..(aliases[spelling] or spelling)] or id
            end
            local score
            if id then
                score=cached_score(history,id)
            elseif readings[target] then
                -- Shape input (or a dictionary reading absent from the model)
                -- selects the best available pronunciation in this history.
                for _, reading_id in ipairs(readings[target]) do
                    local candidate=cached_score(history,reading_id)
                    if not score or candidate>score then score,id=candidate,reading_id end
                end
            else
                id=header.unknown
                score=cached_score(history,id)
            end
            return score,id,lm1,lm2,lm3,math.min(4,count+1)
        end
        function model.logp(prev2,prev1,target)
            local a,b,c,d,n=header.bos,0,0,0,1
            if prev2~="\2" then _,a,b,c,d,n=model.step(a,b,c,d,n,prev2) end
            if prev1~="\2" or prev2~="\2" then _,a,b,c,d,n=model.step(a,b,c,d,n,prev1) end
            return model.step(a,b,c,d,n,target)
        end
        function model.has_observed_bigram(previous,target)
            if header.joint then
                local left=readings[previous]
                local right=readings[target]
                if not left or not right then return false end
                for _, left_id in ipairs(left) do
                    local history=id_bytes(left_id)
                    for _, right_id in ipairs(right) do
                        local _,_,observed=lookup(2,history,1,right_id)
                        if observed then return true end
                    end
                end
                return false
            end
            local left=token_id(previous); local right=token_id(target)
            if left==nil or right==nil then return false end
            local history=id_bytes(left)
            local _,_,observed=lookup(2,history,1,right)
            return observed
        end
        function model.configure_cache(values)
            page_limit=values.page_bytes or page_limit
            pages.limit=page_limit
            index_cache=cache_new(values.index_pages or index_limit)
            context_limit=values.context_entries or context_limit
            step_limit=values.logp_entries or step_limit
            eos_limit=values.eos_entries or eos_limit
            contexts,steps=cache_new(context_limit),cache_new(step_limit)
            eos_contexts=cache_new(eos_limit)
            eos_scores=cache_new(eos_limit)
            pages={values={},keys={},sizes={},next=1,bytes=0,limit=page_limit,slots=math.max(8,(values.index_pages or index_limit)*4)}
        end
        function model.cache_status()
            local entries=0
            for _ in pairs(pages.values) do entries=entries+1 end
            return {page_bytes=pages.bytes,page_limit=pages.limit,page_entries=entries,index_cache_limit=index_cache.limit,
                context_entries=contexts.count,context_limit=contexts.limit,
                step_entries=steps.count,step_limit=steps.limit}
        end
        function model.set_diagnostics(enabled) diagnostics=enabled==true end
        function model.diagnostics()
            local copy={}; for k,v in pairs(counters) do copy[k]=v end; return copy
        end
        function model.trim_caches()
            index_cache=cache_new(index_cache.limit)
            contexts,steps=cache_new(context_limit),cache_new(step_limit)
            eos_contexts=cache_new(eos_limit)
            eos_scores=cache_new(eos_limit)
            pages={values={},keys={},sizes={},next=1,bytes=0,limit=page_limit,slots=pages.slots}
        end
        function model.close()
            if file then file:close(); file=nil end
            model.trim_caches()
        end
        return model
    end)
    if not ok then file:close(); error(result,0) end
    return result
end

return M
