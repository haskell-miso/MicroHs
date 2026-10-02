module Error125(main) where
import Staged

-- Code is meta level, it can not be quoted.
g :: Code Int -> Code (Code Int)
g c = [| [| 1 |] |]

main :: IO ()
main = pure ()
