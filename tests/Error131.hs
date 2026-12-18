module Error131(main) where
import Staged.Low

-- Low code can not be overloaded.
h :: Num a => Low a -> Low a
h x = [| ~x + ~x |]

main :: IO ()
main = pure ()
