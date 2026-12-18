module MetaDict(main) where
import Unsafe.Coerce (unsafeCoerce)

-- A constraint tuple where only some parts mention p.
data Box p = forall a . (Show p, Show a) => Box a

-- Like unsafeLookupStaticPtr: the caller picks the type, so p is never known.
look :: Maybe x
look = unsafeCoerce (Just (Box (42 :: Int) :: Box ()))

main :: IO ()
main =
  case look of
    Just (Box a) -> print a       -- needs Show a, which does not mention p
    Nothing      -> putStrLn "none"
