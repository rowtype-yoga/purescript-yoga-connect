-- | How goroutines of one stream pass chunks to each other, and how many of them may work at once,
-- | waiting no longer than their context lets them: go-io's channels, in a select with the
-- | context's `done`.
module Yoga.Mog.Strom.Handoff
  ( Handoff
  , newHandoff
  , offer
  , receive
  , Permits
  , newPermits
  , acquire
  , release
  , acquireMany
  , releaseMany
  , awaitAllReleased
  ) where

import Prelude

import Data.Maybe (Maybe(..))
import Go.IO (IO)
import Go.IO.Chan (Chan, Polled(..), newBufferedChan, tryReceive, trySend)
import Go.IO.Context (Context, background, isCancelled)
import Go.IO.Select (onDone, onReceive, onSend, select2)
import Go.IO.Semaphore (Semaphore, newSemaphore, size)
import Go.IO.Semaphore as Semaphore

-- | A Go channel. With room for none, each value waits until it's taken.
type Handoff a = Chan a

-- | Room for `room` values that nobody has taken yet.
newHandoff :: forall a. Int -> IO (Handoff a)
newHandoff room = newBufferedChan room

-- | Hands the value over, waiting while there's no room. `false` once the context is done, even
-- | if there is room.
offer :: forall a. Context -> Handoff a -> a -> IO Boolean
offer context handoff value = do
  cancelled <- isCancelled context
  if cancelled then pure false
  else do
    sentAtOnce <- trySend handoff value
    if sentAtOnce then pure true
    else select2
      (onSend handoff value (pure true))
      (onDone context (pure false))

-- | The next value, waiting until there is one. `Nothing` once the context is done.
receive :: forall a. Context -> Handoff a -> IO (Maybe a)
receive context handoff = do
  ready <- tryReceive handoff
  case ready of
    Received value -> pure (Just value)
    _ -> select2
      (onReceive handoff pure)
      (onDone context (pure Nothing))

-- | A semaphore with a unit for each permit. Taking several at once waits, without waking, until
-- | all of them are free: a chunk's worth of permits costs one wait, not one per element.
type Permits = Semaphore

newPermits :: Int -> IO Permits
newPermits count = newSemaphore count

-- | Takes a permit, waiting while all are taken. `false` once the context is done.
acquire :: Context -> Permits -> IO Boolean
acquire context permits = acquireMany context permits 1

release :: Permits -> IO Unit
release permits = releaseMany permits 1

-- | Takes `count` permits at once, waiting until that many are free. `false`, having taken none,
-- | once the context is done.
acquireMany :: Context -> Permits -> Int -> IO Boolean
acquireMany context permits count
  | count <= 0 = pure true
  | otherwise = Semaphore.acquire context permits count

releaseMany :: Permits -> Int -> IO Unit
releaseMany permits count = when (count > 0) (Semaphore.release permits count)

-- | Waits until every permit is back: until every worker is done.
awaitAllReleased :: Permits -> IO Unit
awaitAllReleased permits = do
  _ <- Semaphore.acquire background permits (size permits)
  Semaphore.release permits (size permits)
