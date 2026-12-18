module Error130(main) where
import Staged.Low

-- Low code can not build a list of functions.
g :: Low Int -> Low [Int -> Int]
g x = [| [\ y -> y + ~x] |]

main :: IO ()
main = pure ()
