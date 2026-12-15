module StagedInfer(main) where
import Staged

-- The examples of Staged1 without quotations and splices:
-- the type checker inserts them (see stageCoercion in TypeCheck.hs).

-- [| 1 |] and [| ~x * ~(power (n - 1) x) |]
power :: Int -> Code Int -> Code Int
power 0 _ = 1
power n x = x * power (n - 1) x

-- ~(power 3 [| x |])
cube :: Int -> Int
cube x = power 3 x

-- let n = 2 + 3 in ~(power n [| x |])
power5 :: Int -> Int
power5 x = let n = 2 + 3 in power n x

-- ~(codeInt (sum [1 .. 100]))
staticSum :: Int
staticSum = codeInt (sum [1 .. 100])

-- [| ~(codeInt k) * ~x * ~x + ~(sumSquares ks x) |]
sumSquares :: [Int] -> Code Int -> Code Int
sumSquares [] _ = 0
sumSquares (k : ks) x = codeInt k * x * x + sumSquares ks x

poly :: Int -> Int
poly x = sumSquares [1, 2, 3] x

main :: IO ()
main = do
  print (cube 3)
  print (power5 2)
  print staticSum
  print (poly 2)
