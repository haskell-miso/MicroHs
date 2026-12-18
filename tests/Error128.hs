module Error128(main) where
import Staged.Low

-- A Low quotation can not have a higher order type.
f :: Low ((Int -> Int) -> Int)
f = [| \ g -> g 1 |]

main :: IO ()
main = pure ()
