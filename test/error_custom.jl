struct CustomError <: Exception end
Base.showerror(io::IO, ::CustomError) = print(io, "a custom message")
throw(CustomError())
