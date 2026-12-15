module Error120(main) where
import Staged

-- An error call in compile time code is reported at the splice.
x :: Int
x = ~(codeInt (error "boom"))

main :: IO ()
main = print x
