module Error132(main) where
import Staged
import Staged.Low

-- Only Low code can be spliced into low code.
f :: Code Int -> Low Int
f c = [| ~c + 1 |]

main :: IO ()
main = pure ()
