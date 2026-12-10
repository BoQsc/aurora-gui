module aurora.windowmotion;

import aurora.types : Size, maxInt, minInt;

/** Layout reflow inside an already committed client rectangle. No pixel scale. */
struct WindowLayoutMotion
{
    enum double duration = 0.180;
    Size from;
    Size target;
    double progress = 1.0;
    bool active;

    void begin(Size previous, Size destination, Size minimum)
    {
        target = destination;
        from = Size(minInt(previous.width, target.width),
                    minInt(previous.height, target.height));
        // A shrinking window cannot expose its old oversized layout. Start
        // with a fitted layout and a small bounded inset, then reflow it out.
        if (from == target)
            from = Size(maxInt(minInt(minimum.width, target.width), target.width - 16),
                        maxInt(minInt(minimum.height, target.height), target.height - 16));
        progress = 0;
        active = from != target;
        if (!active) progress = 1;
    }

    void advanceTo(double seconds)
    {
        progress = seconds <= 0 ? 0 : seconds >= duration ? 1 : seconds / duration;
        active = progress < 1 && from != target;
    }

    Size layoutSize() const
    {
        const remaining = 1.0 - progress;
        const eased = 1.0 - remaining * remaining * remaining;
        return Size(from.width + cast(int) ((target.width - from.width) * eased + 0.5),
                    from.height + cast(int) ((target.height - from.height) * eased + 0.5));
    }
}

unittest
{
    WindowLayoutMotion motion;
    motion.begin(Size(1180, 780), Size(1920, 1040), Size(980, 680));
    assert(motion.layoutSize() == Size(1180, 780));
    motion.advanceTo(0.09);
    const halfway = motion.layoutSize();
    assert(halfway.width > 1180 && halfway.width < 1920);
    assert(halfway.height > 780 && halfway.height < 1040);
    motion.advanceTo(0.18);
    assert(!motion.active && motion.layoutSize() == Size(1920, 1040));
    motion.begin(Size(1920, 1040), Size(1180, 780), Size(980, 680));
    assert(motion.layoutSize().width < 1180 && motion.layoutSize().width >= 980);
    assert(motion.layoutSize().height < 780 && motion.layoutSize().height >= 680);
    motion.advanceTo(1);
    assert(motion.layoutSize() == Size(1180, 780));
    motion.begin(Size(1920, 1040), Size(980, 680), Size(980, 680));
    assert(!motion.active && motion.layoutSize() == Size(980, 680));
}
