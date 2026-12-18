module Error134(main) where
import Staged.Low

-- A meta level variable of type Low can not be used in low code without a splice.
f :: Low Int -> Low Int
f x = [| let y = x in y |]

main :: IO ()
main = pure ()
