module Error119(main) where
import Staged

-- An exception in compile time code is reported at the splice.
x :: Int
x = ~(codeInt (1 `div` length ""))

main :: IO ()
main = print x
