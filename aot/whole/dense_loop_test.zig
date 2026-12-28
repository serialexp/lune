test "aot.dense closed plans, fresh roles, captures, stream boundary and holes" {
    const std = @import("std");
    const gpa = std.testing.allocator;
    const cases = [_]struct { [:0]const u8, bool }{
        .{ "local t=0 for i=1,tonumber(arg[1]) do t=t+i end print(t)", true },
        .{ "local function f(x) print('bound') return x end local t={k=4} for i=1,f(t.k) do end", true },
        .{ "local a,b={},{} for i=1,4 do a[i]=i end for p=1,3 do for i=1,#a do b[i]=a[i]+(a[i-1] or 0) end a,b=b,a end print(a[2])", true },
        .{ "for p=1,32 do local a={} for i=1,tonumber(arg[1]) do a[i]=i*0.25 end end", true },
        .{ "local a={} for i=1,6 do if i>3 then break end a[i]=i end print(a[0]==nil)", true },
        .{ "local a={} for i=1,32 do a[i]=i%7 end local z=0 for i=1,#a do z=z+a[i]*i end print(z)", true },
        .{ "local a,b={},{} for i=1,4 do a[i]=i end local z=0 for i=1,#a do z=z+(b[i] or -1) end print(z)", true },
        .{ "local a={1,2,3} for i=#a,1,-1 do a[i]=a[i]+i end print(a[1])", true },
        .{ "local a={} local k=0 for i=1,100 do if i%2==0 then k=k+1 a[k]=i end end print(#a)", true },
        .{ "local a={} local k=0 for i=1,100 do k=k+1 if i%2==0 then a[k]=i end end print(#a)", false },
        .{ "local a={} for i=1,10 do a[i]=i end for j=2,#a-1 do a[j]=a[j-1]+a[j+1] end", true },
        .{ "local a={} for i=1,3 do a[i]=i end a[5]=1", false },
        .{ "local n=tonumber(arg[1]) or 5 local a,b={},{} for i=1,n do a[i],b[i]=i,i end for p=1,5 do b[1]=a[1]+1 b[n]=a[n]+p a,b=b,a end", true },
        .{ "local k=tonumber(arg[1]) local a,b={},{} for i=1,7 do a[i],b[i]=i,i end b[k]=a[k]+1", true },
        .{ "local k=tonumber(arg[1]) local a,b={},{} for i=1,7 do a[i],b[i]=i,i end b[k]=(a[k] or 1)+1", false },
        .{ "local k=tonumber(arg[1]) local a,b={},{} for i=1,7 do a[i],b[i]=i,i end b[k]=a[2]+1", false },
        .{ "local k=tonumber(arg[1]) local a,b={},{} for i=1,7 do a[i],b[i]=i,i end a[8]=1 b[k]=a[k]+1", false },
        .{ "local n=tonumber(arg[1]) or 5 local a,b={},{} for i=1,n do a[i],b[i]=i,i end for i=1,n do local l=a[i-1] local v=a[i] if l then v=v+l end b[i]=v end", true },
        .{ "local n=tonumber(arg[1]) or 5 local a,b={},{} for i=1,n do a[i],b[i]=i,i end for i=1,n do local l=a[i-1] local v=a[i+1] if l then v=v+l end b[i]=v end", false },
        .{ "local n=tonumber(arg[1]) or 4 local a,b={},{} for i=1,7 do a[i],b[i]=i*0.25,i*0.25 end for i=2,n do local l=a[i-1] b[i]=l+1 a[i]=a[i]+l end", false },
        .{ "local a={} for i=1,5 do if i==1 then a[i]=2 else a[i]=i end end", true },
        .{ "local a,b={},{} for i=1,5 do if i==1 then b[i]=2 else a[i]=i end end", false },
        .{ "local n=math.floor(tonumber(arg[1]) or 7) local a={} for i=1,n do a[i]=i end if n>=2 then for i=n-1,1,-1 do a[i]=a[i]+i end end", true },
        .{ "local n=tonumber(arg[1]) or 7 local a={} for i=1,n do a[i]=i end for i=n-1,1,-1 do a[i]=a[i]+a[i+1] end", true },
        .{ "local n=tonumber(arg[1]) or 7 local a={} for i=1,n do a[i]=i end for i=2,n-1 do a[i]=a[i-1]+a[i+1] end", true },
        .{ "local n=tonumber(arg[1]) or 7 local a={} for i=1,n do a[i]=i end for i=2,n-1 do a[i]=(a[i] or 1)+1 end", false },
        .{ "local n=tonumber(arg[1]) or 7 local a,b={},{} for i=1,n do a[i],b[i]=i,i end b[1]=a[1] b[n]=a[n]", true },
        .{ "local n=tonumber(arg[1]) or 1 local a={} for i=1,n do a[i]=i end for i=2,n do a[i]=i end", true },
        .{ "local n=tonumber(arg[1]) or 1 local a={} for i=1,n do a[i]=i end for i=2,n-1 do a[i]=i break end", false },
        .{ "local n=tonumber(arg[1]) or 1 if n<2 then return end local a={} for i=1,n do a[i]=i end for i=2,n-1 do a[i]=a[i+1] end", true },
        .{ "local n=tonumber(arg[1]) or 1 if n<2 then return end local a={} for i=1,n do a[i]=i end for i=n-1,1,-1 do a[i]=1 end", false },
        .{ "local n=math.floor(tonumber(arg[1]) or 1) if n<2 then return end local a={} for i=1,n do a[i]=i end for i=n-1,1,-1 do a[i]=i end", true },
        .{ "local n=tonumber(arg[1]) or 5 local a,b={},{} for i=1,n do a[i]=i end for p=1,5 do for i=1,n do b[i]=a[i] end a,b=b,a end", true },
        .{ "local n=tonumber(arg[1]) or 5 local a,b={},{} for i=1,n do a[i]=i end for p=1,5 do for i=1,n do b[i]=a[i] if i>2 then break end end a,b=b,a end", false },
        .{ "local n=tonumber(arg[1]) or 1 local a={} for i=1,n do a[i]=i end if #a<3 then return end local x=1 x=x+1 x=x+1 x=x+1 x=x+1 x=x+1 x=x+1 x=x+1 x=x+1 x=x+1 x=x+1 x=x+1 x=x+1 x=x+1 x=x+1 x=x+1 x=x+1 a[3]=x", true },
        .{ "local a={} for i=1,3 do a[i]=i end a[tonumber(arg[1])]=1", false },
        .{ "local c={stop=tonumber(arg[1])} local function f(t) return t.stop end local function g() return f(c) end for i=1,g() do end", true },
        .{ "local x=2 local function f() return x end x=4 for i=1,f() do end", false },
        .{ "local function f() return 1,3,1 end local x,y,z=f() for i=x,y,z do end", true },
        .{ "local function f(t) t.stop=5 end local t={stop=2} f(t) for i=1,t.stop do end", true },
        .{ "local function f(x) return tonumber(x,16) end for i=1,f(arg[1]) do end", true },
        .{ "for i=math.maxinteger,math.huge do end print(math.mininteger,math.pi)", true },
        .{ "local n=tonumber(arg[1]) or 7 local a,b={},{} for i=1,n do a[i],b[i]=i,i end local function step(x,y,k) y[1]=x[1]+1 for i=1,k do y[i]=x[i]+1 end end for p=1,5 do step(a,b,n) a,b=b,a end", true },
        .{ "local n=tonumber(arg[1]) or 7 local a,b={},{} for i=1,n do a[i]=i end local function step(x,y,k) for i=1,k do local l2,l1,r1,r2=x[i-2],x[i-1],x[i+1],x[i+2] local v=x[i] if l2==nil then l2=0 end if l1==nil then l1=0 end if r1==nil then r1=0 end if r2==nil then r2=0 end y[i]=(v+l2+l1+r1+r2)%997 end end for p=1,5 do step(a,b,n) a,b=b,a end print(a[1])", true },
        .{ "local n=tonumber(arg[1]) or 7 local a,b={},{} for i=1,n do a[i]=i end local function step(x,y,k) local l2,l1,r1,r2 for i=1,k do l2,l1,r1,r2=x[i-2],x[i-1],x[i+1],x[i+2] if l2==nil then l2=0 end if l1==nil then l1=0 end if r1==nil then r1=0 end if r2==nil then r2=0 end y[i]=(x[i]+l2+l1+r1+r2)%997 end end for p=1,5 do step(a,b,n) a,b=b,a end print(a[1])", true },
        .{ "local n=tonumber(arg[1]) or 7 local m=997 local a,b={},{} for i=1,n do a[i]=i end local function step(x,y,k) for i=1,k do local l1,r1=x[i-1] or 0,x[i+1] or 0 y[i]=(x[i]+l1+r1)%m end end for p=1,5 do step(a,b,n) a,b=b,a end print(a[1])", true },
        .{ "local n=tonumber(arg[1]) or 7 local m=tonumber(arg[2],10) or 997 local a,b={},{} for i=1,n do a[i]=i end local function step(x,y,k) for i=1,k do local l1,r1=x[i-1] or 0,x[i+1] or 0 y[i]=(x[i]+l1+r1)%m end end for p=1,5 do step(a,b,n) a,b=b,a end print(a[1])", true },
        .{ "local n=tonumber(arg[1]) or 7 local a,b={},{} for i=1,n do a[i]=i end local function step(x,y) for i=1,#x do local l1,r1=x[i-1] or 0,x[i+1] or 0 y[i]=(x[i]+l1+r1)%997 end end for p=1,5 do step(a,b) a,b=b,a end print(a[1])", true },
        .{ "local n=tonumber(arg[1]) or 7 local s=1 if n>10 then s=2 end local a,b={},{} for i=1,n do a[i],b[i]=i,0 end local function step(x,y,k,st) for i=1,k,st do local l1,r1=x[i-1] or 0,x[i+1] or 0 y[i]=(x[i]+l1+r1)%997 end end for p=1,5 do step(a,b,n,s) a,b=b,a end print(a[1])", true },
        .{ "local n=tonumber(arg[1]) or 7 local a,b={},{} for i=1,n do a[i],b[i]=i,0 end local cfg={lo=1,hi=n,st=1,mod=997} local function step(x,y,lo,hi,st,m) for i=lo,hi,st do local l2,l1,r1,r2=x[i-2],x[i-1],x[i+1],x[i+2] if l2==nil then l2=0 end if l1==nil then l1=0 end if r1==nil then r1=0 end if r2==nil then r2=0 end y[i]=(l2+l1+x[i]+r1+r2)%m end end for p=1,5 do step(a,b,cfg.lo,cfg.hi,cfg.st,cfg.mod) a,b=b,a end print(a[1])", true },
        .{ "local n=tonumber(arg[1]) or 7 local a,b={},{} for i=1,n do a[i],b[i]=i*0.5,0.0 end local cfg={lo=1,hi=n,st=1,scale=0.25} local function step(x,y,lo,hi,st,sc) for i=lo,hi,st do y[i]=x[i]*sc end end for p=1,3 do step(a,b,cfg.lo,cfg.hi,cfg.st,cfg.scale) a,b=b,a end print(a[1])", true },
        .{ "local n=tonumber(arg[1]) or 7 local s=1 if n>10 then s=2 end local a,b={},{} for i=1,n do a[i]=i end local function step(x,y,k,st) for i=1,k,st do y[i]=x[i] end end for p=1,5 do step(a,b,n,s) a,b=b,a end print(a[1])", false },
        .{ "local n=tonumber(arg[1]) or 5 local a,b={},{} for i=1,n do a[i]=i end local function step(x,y,k) for i=1,k do y[i]=x[i] if i>2 then break end end end for p=1,5 do step(a,b,n) a,b=b,a end", false },
        .{ "local n=tonumber(arg[1]) or 5 local a,b={},{} for i=1,n do a[i]=i end local function step(x,y,k) if k>2 then return end for i=1,k do y[i]=x[i] end end for p=1,5 do step(a,b,n) a,b=b,a end", false },
        .{ "local n=tonumber(arg[1]) or 5 local a,b={},{} for i=1,n do a[i]=i end local function step(x,y,k) for i=1,k do y[i]=x[i] end end for p=1,5 do if p>1 then step(a,b,n) end a,b=b,a end", false },
        .{ "local k=tonumber(arg[1]) local a,b={},{} for i=1,3 do a[i],b[i]=i,i end local function grow(t) t[4]=4 end grow(a) b[k]=a[k]+1", false },
        .{ "local k=tonumber(arg[1]) local a,b={},{} for i=1,3 do a[i],b[i]=i,i end local function f(x,y,j) y[j]=x[j]+1 end a[4]=4 f(a,b,k)", false },
        .{ "for i=1,3 do print(i) end", false },
        .{ "local function f(x) print(x) return x end for i=1,3 do local y=f(i) end", false },
        .{ "local a={} for i=1,3 do if i>1 then a[i]=i end end print(#a)", false },
        .{ "local a={} for i=1,3 do a[i]=i a[i]=i/2 end", false },
        .{ "local a={} for i=1,3 do a[i]=i end a[1]=nil print(#a)", false },
        .{ "local a={} for i=1,3 do a[i]=i end print(a)", false },
        .{ "local x=0 local function f() x=x+1 return x end for i=1,f() do end", false },
        .{ "local a={} for i=1,3 do a[i]=i end io.write('unsupported')", false },
    };
    for (cases) |case| {
        const source = case[0];
        var diags = @import("../../src/diag.zig").Diagnostics.init(gpa);
        defer diags.deinit();
        var tree = try @import("../../src/parser.zig").parse(gpa, source, &diags);
        defer tree.deinit();
        var heap = @import("../../src/gc.zig").Heap.init(gpa);
        defer heap.deinit();
        var chunk = try @import("../../src/compiler.zig").compileWithOptions(gpa, &heap, source, tree.root, &diags, .{ .known_globals = &@import("globals.zig").reserved });
        defer chunk.deinit();
        try std.testing.expect(!diags.hasErrors());
        var options = @import("passes.zig").Options{};
        const code = try @import("dense_loop.zig").compile(gpa, chunk.proto, "probe", &options);
        defer if (code) |bytes| gpa.free(bytes);
        errdefer std.debug.print("{s}\n", .{source});
        try std.testing.expectEqual(case[1], code != null);
        try std.testing.expectEqual(case[1], options.ops != 0);
    }
}
test "aot.dense saturating work caps fail before publication" {
    const std = @import("std");
    const Budget = @import("dense_loop_cfg.zig").Budget;
    var b = Budget{ .n = 8 };
    try b.dependency(128);
    try std.testing.expectError(error.Outside, b.dependency(1));
    try b.charge(1024);
    try std.testing.expectError(error.Outside, b.charge(~@as(usize, 0)));
    try b.clone(128);
    try std.testing.expectError(error.Outside, b.clone(1));
}
