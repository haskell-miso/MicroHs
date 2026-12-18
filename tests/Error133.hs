module Error133(main) where
import Staged.Low

-- Low code can only use primitives, constructors, and local definitions.
f :: Low Int -> Low Int
f x = [| length [~x] |]

g :: Int -> Int
g n = ~(f [| n |])

main :: IO ()
main = pure ()
