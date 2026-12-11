-- | How goroutines of one stream pass chunks to each other, and how many of them may work at once,
-- | waiting no longer than their context lets them. A handoff is go-io's weighted queue: it counts
-- | what it holds in elements, so it holds as many however they're chunked, and handing over costs
-- | one lock where a channel in a select with the context's `done` costs several.
module Yoga.Mog.Strom.Handoff
  ( Handoff
  , newHandoff
  , offer
  , receive
  , Permits
  , newPermits
  , acquire
  , release
  , awaitAllReleased
  ) where

import Prelude

import Data.Maybe (Maybe)
import Go.IO (IO)
import Go.IO.Context (Context, background)
import Go.IO.Queue (Queue, newQueue, put, take)
import Go.IO.Semaphore (Semaphore, newSemaphore, size)
import Go.IO.Semaphore as Semaphore

-- | Values that each weigh some number of elements. With room for none, each value waits until
-- | it's taken.
type Handoff a = Queue a

-- | Room for values weighing `room` elements in all that nobody has taken yet. A single heavier
-- | value still goes in once the handoff is empty.
newHandoff :: forall a. Int -> IO (Handoff a)
newHandoff room = newQueue room

-- | Hands over the value, weighing `elements`, waiting while there's no room for it. `false`,
-- | having handed over nothing, once the context is done.
offer :: forall a. Context -> Handoff a -> Int -> a -> IO Boolean
offer context handoff elements value = put context handoff elements value

-- | The next value, waiting until there is one. `Nothing` once the context is done.
receive :: forall a. Context -> Handoff a -> IO (Maybe a)
receive context handoff = take context handoff

-- | A semaphore with a unit for each permit.
type Permits = Semaphore

newPermits :: Int -> IO Permits
newPermits count = newSemaphore count

-- | Takes a permit, waiting while all are taken. `false` once the context is done.
acquire :: Context -> Permits -> IO Boolean
acquire context permits = Semaphore.acquire context permits 1

release :: Permits -> IO Unit
release permits = Semaphore.release permits 1

-- | Waits until every permit is back: until every worker is done.
awaitAllReleased :: Permits -> IO Unit
awaitAllReleased permits = do
  _ <- Semaphore.acquire background permits (size permits)
  Semaphore.release permits (size permits)
