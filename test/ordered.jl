for i in 1:20
    println("line $i a")
    println(stdout, "line $i b")
    print(stdout, "line $i c\n")
    flush(stdout)
    println(stderr, "line $i d")
end
