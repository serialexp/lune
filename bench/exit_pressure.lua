-- Exit pressure: the adversarial shape for doc 89's budgets (§8). One loop
-- carries 64 locals, takes 64 conditional branches that each fire now and
-- then (every one is a trace exit; together about one iteration in nine
-- takes one), and stores into a table every
-- iteration. It is the worst shape for exit liveness (every carried value
-- is live at every exit), exit snapshots (wide), restore cost, and native
-- code size. Board rows against it bound doc 89's compile-time, snapshot
-- memory and code-size budgets; it is not a speed target in itself.
--
-- @bench args="200000" luajit=compatible

local function run(n)
    local v1, v2, v3, v4, v5, v6, v7, v8, v9, v10, v11, v12, v13, v14, v15, v16, v17, v18, v19, v20,
        v21, v22, v23, v24, v25, v26, v27, v28, v29, v30, v31, v32
    local v33, v34, v35, v36, v37, v38, v39, v40, v41, v42, v43, v44, v45, v46, v47, v48, v49, v50,
        v51, v52, v53, v54, v55, v56, v57, v58, v59, v60, v61, v62, v63, v64
    v1 = 1
    v2 = 2
    v3 = 3
    v4 = 4
    v5 = 5
    v6 = 6
    v7 = 7
    v8 = 8
    v9 = 9
    v10 = 10
    v11 = 11
    v12 = 12
    v13 = 13
    v14 = 14
    v15 = 15
    v16 = 16
    v17 = 17
    v18 = 18
    v19 = 19
    v20 = 20
    v21 = 21
    v22 = 22
    v23 = 23
    v24 = 24
    v25 = 25
    v26 = 26
    v27 = 27
    v28 = 28
    v29 = 29
    v30 = 30
    v31 = 31
    v32 = 32
    v33 = 33
    v34 = 34
    v35 = 35
    v36 = 36
    v37 = 37
    v38 = 38
    v39 = 39
    v40 = 40
    v41 = 41
    v42 = 42
    v43 = 43
    v44 = 44
    v45 = 45
    v46 = 46
    v47 = 47
    v48 = 48
    v49 = 49
    v50 = 50
    v51 = 51
    v52 = 52
    v53 = 53
    v54 = 54
    v55 = 55
    v56 = 56
    v57 = 57
    v58 = 58
    v59 = 59
    v60 = 60
    v61 = 61
    v62 = 62
    v63 = 63
    v64 = 64
    local out = {}
    for i = 1, n do
        v1 = (v1 + i) % 1000003
        if i % 224 == 0 then
            v1 = v1 + 1
        end
        v2 = (v2 + i) % 1000003
        if i % 237 == 0 then
            v2 = v2 + 2
        end
        v3 = (v3 + i) % 1000003
        if i % 250 == 0 then
            v3 = v3 + 3
        end
        v4 = (v4 + i) % 1000003
        if i % 263 == 0 then
            v4 = v4 + 4
        end
        v5 = (v5 + i) % 1000003
        if i % 276 == 0 then
            v5 = v5 + 5
        end
        v6 = (v6 + i) % 1000003
        if i % 289 == 0 then
            v6 = v6 + 6
        end
        v7 = (v7 + i) % 1000003
        if i % 302 == 0 then
            v7 = v7 + 7
        end
        v8 = (v8 + i) % 1000003
        if i % 315 == 0 then
            v8 = v8 + 8
        end
        v9 = (v9 + i) % 1000003
        if i % 328 == 0 then
            v9 = v9 + 9
        end
        v10 = (v10 + i) % 1000003
        if i % 341 == 0 then
            v10 = v10 + 10
        end
        v11 = (v11 + i) % 1000003
        if i % 354 == 0 then
            v11 = v11 + 11
        end
        v12 = (v12 + i) % 1000003
        if i % 367 == 0 then
            v12 = v12 + 12
        end
        v13 = (v13 + i) % 1000003
        if i % 380 == 0 then
            v13 = v13 + 13
        end
        v14 = (v14 + i) % 1000003
        if i % 393 == 0 then
            v14 = v14 + 14
        end
        v15 = (v15 + i) % 1000003
        if i % 406 == 0 then
            v15 = v15 + 15
        end
        v16 = (v16 + i) % 1000003
        if i % 419 == 0 then
            v16 = v16 + 16
        end
        v17 = (v17 + i) % 1000003
        if i % 432 == 0 then
            v17 = v17 + 17
        end
        v18 = (v18 + i) % 1000003
        if i % 445 == 0 then
            v18 = v18 + 18
        end
        v19 = (v19 + i) % 1000003
        if i % 458 == 0 then
            v19 = v19 + 19
        end
        v20 = (v20 + i) % 1000003
        if i % 471 == 0 then
            v20 = v20 + 20
        end
        v21 = (v21 + i) % 1000003
        if i % 484 == 0 then
            v21 = v21 + 21
        end
        v22 = (v22 + i) % 1000003
        if i % 497 == 0 then
            v22 = v22 + 22
        end
        v23 = (v23 + i) % 1000003
        if i % 510 == 0 then
            v23 = v23 + 23
        end
        v24 = (v24 + i) % 1000003
        if i % 523 == 0 then
            v24 = v24 + 24
        end
        v25 = (v25 + i) % 1000003
        if i % 536 == 0 then
            v25 = v25 + 25
        end
        v26 = (v26 + i) % 1000003
        if i % 549 == 0 then
            v26 = v26 + 26
        end
        v27 = (v27 + i) % 1000003
        if i % 562 == 0 then
            v27 = v27 + 27
        end
        v28 = (v28 + i) % 1000003
        if i % 575 == 0 then
            v28 = v28 + 28
        end
        v29 = (v29 + i) % 1000003
        if i % 588 == 0 then
            v29 = v29 + 29
        end
        v30 = (v30 + i) % 1000003
        if i % 601 == 0 then
            v30 = v30 + 30
        end
        v31 = (v31 + i) % 1000003
        if i % 614 == 0 then
            v31 = v31 + 31
        end
        v32 = (v32 + i) % 1000003
        if i % 627 == 0 then
            v32 = v32 + 32
        end
        v33 = (v33 + i) % 1000003
        if i % 640 == 0 then
            v33 = v33 + 33
        end
        v34 = (v34 + i) % 1000003
        if i % 653 == 0 then
            v34 = v34 + 34
        end
        v35 = (v35 + i) % 1000003
        if i % 666 == 0 then
            v35 = v35 + 35
        end
        v36 = (v36 + i) % 1000003
        if i % 679 == 0 then
            v36 = v36 + 36
        end
        v37 = (v37 + i) % 1000003
        if i % 692 == 0 then
            v37 = v37 + 37
        end
        v38 = (v38 + i) % 1000003
        if i % 705 == 0 then
            v38 = v38 + 38
        end
        v39 = (v39 + i) % 1000003
        if i % 718 == 0 then
            v39 = v39 + 39
        end
        v40 = (v40 + i) % 1000003
        if i % 731 == 0 then
            v40 = v40 + 40
        end
        v41 = (v41 + i) % 1000003
        if i % 744 == 0 then
            v41 = v41 + 41
        end
        v42 = (v42 + i) % 1000003
        if i % 757 == 0 then
            v42 = v42 + 42
        end
        v43 = (v43 + i) % 1000003
        if i % 770 == 0 then
            v43 = v43 + 43
        end
        v44 = (v44 + i) % 1000003
        if i % 783 == 0 then
            v44 = v44 + 44
        end
        v45 = (v45 + i) % 1000003
        if i % 796 == 0 then
            v45 = v45 + 45
        end
        v46 = (v46 + i) % 1000003
        if i % 809 == 0 then
            v46 = v46 + 46
        end
        v47 = (v47 + i) % 1000003
        if i % 822 == 0 then
            v47 = v47 + 47
        end
        v48 = (v48 + i) % 1000003
        if i % 835 == 0 then
            v48 = v48 + 48
        end
        v49 = (v49 + i) % 1000003
        if i % 848 == 0 then
            v49 = v49 + 49
        end
        v50 = (v50 + i) % 1000003
        if i % 861 == 0 then
            v50 = v50 + 50
        end
        v51 = (v51 + i) % 1000003
        if i % 874 == 0 then
            v51 = v51 + 51
        end
        v52 = (v52 + i) % 1000003
        if i % 887 == 0 then
            v52 = v52 + 52
        end
        v53 = (v53 + i) % 1000003
        if i % 900 == 0 then
            v53 = v53 + 53
        end
        v54 = (v54 + i) % 1000003
        if i % 913 == 0 then
            v54 = v54 + 54
        end
        v55 = (v55 + i) % 1000003
        if i % 926 == 0 then
            v55 = v55 + 55
        end
        v56 = (v56 + i) % 1000003
        if i % 939 == 0 then
            v56 = v56 + 56
        end
        v57 = (v57 + i) % 1000003
        if i % 952 == 0 then
            v57 = v57 + 57
        end
        v58 = (v58 + i) % 1000003
        if i % 965 == 0 then
            v58 = v58 + 58
        end
        v59 = (v59 + i) % 1000003
        if i % 978 == 0 then
            v59 = v59 + 59
        end
        v60 = (v60 + i) % 1000003
        if i % 991 == 0 then
            v60 = v60 + 60
        end
        v61 = (v61 + i) % 1000003
        if i % 1004 == 0 then
            v61 = v61 + 61
        end
        v62 = (v62 + i) % 1000003
        if i % 1017 == 0 then
            v62 = v62 + 62
        end
        v63 = (v63 + i) % 1000003
        if i % 1030 == 0 then
            v63 = v63 + 63
        end
        v64 = (v64 + i) % 1000003
        if i % 1043 == 0 then
            v64 = v64 + 64
        end
        out[i % 509 + 1] = v1 + v64
        out[i % 257 + 1] = v32 - v33
    end
    local s = 0
    for j = 1, #out do
        s = (s + out[j]) % 1000003
    end
    s = (s + v1) % 1000003
    s = (s + v2) % 1000003
    s = (s + v3) % 1000003
    s = (s + v4) % 1000003
    s = (s + v5) % 1000003
    s = (s + v6) % 1000003
    s = (s + v7) % 1000003
    s = (s + v8) % 1000003
    s = (s + v9) % 1000003
    s = (s + v10) % 1000003
    s = (s + v11) % 1000003
    s = (s + v12) % 1000003
    s = (s + v13) % 1000003
    s = (s + v14) % 1000003
    s = (s + v15) % 1000003
    s = (s + v16) % 1000003
    s = (s + v17) % 1000003
    s = (s + v18) % 1000003
    s = (s + v19) % 1000003
    s = (s + v20) % 1000003
    s = (s + v21) % 1000003
    s = (s + v22) % 1000003
    s = (s + v23) % 1000003
    s = (s + v24) % 1000003
    s = (s + v25) % 1000003
    s = (s + v26) % 1000003
    s = (s + v27) % 1000003
    s = (s + v28) % 1000003
    s = (s + v29) % 1000003
    s = (s + v30) % 1000003
    s = (s + v31) % 1000003
    s = (s + v32) % 1000003
    s = (s + v33) % 1000003
    s = (s + v34) % 1000003
    s = (s + v35) % 1000003
    s = (s + v36) % 1000003
    s = (s + v37) % 1000003
    s = (s + v38) % 1000003
    s = (s + v39) % 1000003
    s = (s + v40) % 1000003
    s = (s + v41) % 1000003
    s = (s + v42) % 1000003
    s = (s + v43) % 1000003
    s = (s + v44) % 1000003
    s = (s + v45) % 1000003
    s = (s + v46) % 1000003
    s = (s + v47) % 1000003
    s = (s + v48) % 1000003
    s = (s + v49) % 1000003
    s = (s + v50) % 1000003
    s = (s + v51) % 1000003
    s = (s + v52) % 1000003
    s = (s + v53) % 1000003
    s = (s + v54) % 1000003
    s = (s + v55) % 1000003
    s = (s + v56) % 1000003
    s = (s + v57) % 1000003
    s = (s + v58) % 1000003
    s = (s + v59) % 1000003
    s = (s + v60) % 1000003
    s = (s + v61) % 1000003
    s = (s + v62) % 1000003
    s = (s + v63) % 1000003
    s = (s + v64) % 1000003
    return s
end

local N = tonumber(arg and arg[1]) or 200000
io.write(string.format("checksum %d\n", run(N)))
