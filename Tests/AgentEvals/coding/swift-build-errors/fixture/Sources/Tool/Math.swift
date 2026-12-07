func square(_ x: Int) -> Int {
    return x * x
}

func sumOfSquares(_ values: [Int]) -> Int {
    var total = 0
    for v in values {
        total += square(v)
    }
    return total
}
