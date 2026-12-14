module Error121(main) where
import Staged

-- A meta level variable can not be used inside a quotation.
f :: Int -> Code Int
f x = [| x |]

main :: IO ()
main = pure ()
