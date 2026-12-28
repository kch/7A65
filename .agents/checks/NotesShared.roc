## Types and values another module builds and matches, for the claims
## about modules in NotesChecks.roc.
NotesShared :: [].{
	Shape : [Circle(U64), Square(U64)]

	area : Shape -> U64
	area = |s| match s {
		Circle(r) => 3 * r * r
		Square(side) => side * side
	}

	built : Shape
	built = Square(4)

	StarCount :: U8.{
		from : U8 -> Try(StarCount, [OutOfRange])
		from = |n| if (n <= 5) Ok(StarCount.(n)) else Err(OutOfRange)
		count : StarCount -> U8
		count = |StarCount.(n)| n
		is_eq : StarCount, StarCount -> Bool
		is_eq = |StarCount.(a), StarCount.(b)| a == b
	}
}
