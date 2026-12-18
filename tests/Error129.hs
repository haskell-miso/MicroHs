module Error129(main) where
import Staged.Low

-- Low code can not use a higher order function.
f :: Low [Int] -> Low [Int]
f xs = [| map (\ x -> x + 1) ~xs |]

main :: IO ()
main = pure ()
